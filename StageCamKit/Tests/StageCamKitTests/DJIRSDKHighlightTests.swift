import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Helpers & Test Doubles

private func highlightHex(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

private func highlightBytesFromHex(_ hex: String) -> [UInt8] {
    let clean = hex.replacingOccurrences(of: " ", with: "")
    var out: [UInt8] = []
    out.reserveCapacity(clean.count / 2)
    var index = clean.startIndex
    while index < clean.endIndex {
        let next = clean.index(index, offsetBy: 2)
        out.append(UInt8(clean[index..<next], radix: 16)!)
        index = next
    }
    return out
}

@MainActor
private final class SpyRSDKHighlightTarget: DJIRSDKHighlightMirrorTarget {
    let cameraID: UUID
    let nickname: String
    var model: CameraModel
    var modelId: Int?
    var rsdkDeviceId: UInt16?
    var isConnected: Bool
    var recordingState: StageCamKit.RecordingState
    var lastRecordingTelemetryAt: MonotonicInstant?
    var stopPending: Bool
    var isInPlaybackMode: Bool
    var shootingMode: DJIRSDKHighlightShootingMode?
    var nextSeq: UInt16 = 1
    var sendError: Error?

    private(set) var transmittedFrames: [[UInt8]] = []

    init(
        cameraID: UUID = UUID(),
        nickname: String,
        model: CameraModel,
        modelId: Int? = nil,
        rsdkDeviceId: UInt16? = nil,
        isConnected: Bool = true,
        recordingState: StageCamKit.RecordingState = .recording(elapsedSeconds: 12),
        lastRecordingTelemetryAt: MonotonicInstant? = MonotonicInstant(.seconds(100)),
        stopPending: Bool = false,
        isInPlaybackMode: Bool = false,
        shootingMode: DJIRSDKHighlightShootingMode? = .video
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.model = model
        self.modelId = modelId
        self.rsdkDeviceId = rsdkDeviceId
        self.isConnected = isConnected
        self.recordingState = recordingState
        self.lastRecordingTelemetryAt = lastRecordingTelemetryAt
        self.stopPending = stopPending
        self.isInPlaybackMode = isInPlaybackMode
        self.shootingMode = shootingMode
    }

    func currentHighlightSafetyContext(now: MonotonicInstant) -> DJIRSDKHighlightSafetyContext {
        DJIRSDKHighlightSafetyContext(
            model: model,
            modelId: modelId,
            rsdkDeviceId: rsdkDeviceId,
            isConnected: isConnected,
            recordingState: recordingState,
            lastRecordingTelemetryAt: lastRecordingTelemetryAt,
            now: now,
            stopPending: stopPending,
            isInPlaybackMode: isInPlaybackMode,
            shootingMode: shootingMode
        )
    }

    func nextHighlightSequenceNumber() -> UInt16 {
        let current = nextSeq
        nextSeq &+= 1
        return current
    }

    func enqueueRSDKHighlightWireBytes(_ bytes: [UInt8]) throws {
        if let sendError {
            throw sendError
        }
        transmittedFrames.append(bytes)
    }
}

private struct SimulatedBLEWriteError: LocalizedError {
    var errorDescription: String? { "BLE peripheral disconnected" }
}

@MainActor
private final class HighlightTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var nextSeq: UInt16 = 0xC100
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?

    init(host: String) { self.host = host }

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
private final class HighlightTestTransport: DJIStationTransport {
    var handlesByHost: [String: HighlightTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var responder: (@MainActor (String, UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = HighlightTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            self?.responder?(host, seq, frame, onFrame)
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

private func makeHighlightStatusFrame(recording: Bool) -> Duml.Frame {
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

// MARK: - Test Suite

@Suite("DJI R SDK Recording-Only Highlight Mirror (0xAA 00/11) & DUML 02/FF Readback")
struct DJIRSDKHighlightTests {

    // MARK: - R SDK (0xAA) CRC-16, CRC-32 & Golden Frames

    @Test("R SDK CRC-16, CRC-32, and frame codec reproduce official DJI golden Connection Request frames byte-for-byte")
    func rsdkGoldenFramesAndCRCs() {
        // Golden frames verified in dji-sdk/Osmo-GPS-Controller-Demo & retweakeverything/osmo-action-remote.
        let goldenHexFrames = [
            "AA330002000000000100982F00197856341206383456789ABC00000000000000000000000000000000FE1F00000000796C667C",
            "AA330002000000000100982F00197856341206383456789ABC00000000000000000000000000000000191A0000000033C8C7BF",
            "AA330002000000000100982F00197856341206383456789ABC000000000000000000000000000000008F1200000000AC768844",
            "AA330002000000000100982F00197856341206383456789ABC00000000000000000000000000000000050B00000000E1B45396",
        ]

        for hex in goldenHexFrames {
            let raw = highlightBytesFromHex(hex)
            let expectedCRC16 = UInt16(raw[10]) | (UInt16(raw[11]) << 8)
            let expectedCRC32 = UInt32(raw[raw.count - 4])
                | (UInt32(raw[raw.count - 3]) << 8)
                | (UInt32(raw[raw.count - 2]) << 16)
                | (UInt32(raw[raw.count - 1]) << 24)

            #expect(DJIRSDKCRC.crc16(raw[0..<10]) == expectedCRC16)
            #expect(DJIRSDKCRC.crc32(raw[0..<(raw.count - 4)]) == expectedCRC32)

            let decoded = DJIRSDKCodec.decode(raw)
            guard case .success(let frame) = decoded else {
                Issue.record("Failed to decode golden R SDK frame: \(decoded)")
                return
            }
            #expect(frame.cmdSet == 0x00)
            #expect(frame.cmdId == 0x19)
            #expect(frame.seq == 1)
            #expect(frame.cmdType == 0x02)
            #expect(DJIRSDKCodec.encode(frame) == raw)
        }
    }

    @Test("R SDK decoder rejects corrupted header CRC-16, corrupted payload CRC-32, bad SOF, and length mismatch")
    func rsdkDecoderRejectsCorruption() {
        let valid = highlightBytesFromHex("AA330002000000000100982F00197856341206383456789ABC00000000000000000000000000000000FE1F00000000796C667C")

        var badHeader = valid
        badHeader[8] ^= 0x01
        let badHeaderResult = DJIRSDKCodec.decode(badHeader)
        let isCRC16Error: Bool = {
            if case .failure(.crc16Mismatch) = badHeaderResult { return true }
            return false
        }()
        #expect(isCRC16Error)

        var badPayload = valid
        badPayload[14] ^= 0xFF
        let badPayloadResult = DJIRSDKCodec.decode(badPayload)
        let isCRC32Error: Bool = {
            if case .failure(.crc32Mismatch) = badPayloadResult { return true }
            return false
        }()
        #expect(isCRC32Error)

        var badSOF = valid
        badSOF[0] = 0x55
        #expect(DJIRSDKCodec.decode(badSOF) == .failure(.invalidSOF(0x55)))

        let truncated = Array(valid.dropLast())
        #expect(DJIRSDKCodec.decode(truncated) == .failure(.lengthMismatch(declared: 0x33, actual: valid.count - 1)))
        #expect(DJIRSDKCodec.decode([0xAA, 0x04]) == .failure(.tooShort(actual: 2)))
    }

    // MARK: - Model Gating & Critical Recording-Only Safety Gate (0x00/0x11)

    @Test("R SDK 0x00/0x11 highlight mirror accepts only consistent Action 4 / 5 Pro / 6 identities and rejects conflicts and Xtra rebadges")
    func rsdkModelGatingAndConflictRejection() {
        #expect(DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0014, name: "Osmo Action 4"), modelId: 0x0014, rsdkDeviceId: 0xFF33))
        #expect(DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0015, name: "Osmo Action 5 Pro"), modelId: 0x0015, rsdkDeviceId: 0xFF44))
        #expect(DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6"), modelId: 0x0018, rsdkDeviceId: 0xFF55))
        #expect(DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel(name: "Osmo Action 6"), rsdkDeviceId: 0xFF55))

        // Unsupported DJI models.
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3"), modelId: 0x0020))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0021, name: "Osmo Pocket 4"), modelId: 0x0021))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro"), modelId: 0x0022))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano"), modelId: 0x0019))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0017, name: "Osmo 360"), modelId: 0x0017))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0012, name: "Osmo Action 3"), modelId: 0x0012))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel.resolve(modelId: 0x0070, name: "Mavic 3"), modelId: 0x0070))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: CameraModel(name: "Unknown Camera")))

        // Conflicting identities MUST be refused (never let rsdkDeviceId override Pocket 3 or mismatched BLE modelId).
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: pocket3, modelId: 0x0020, rsdkDeviceId: 0xFF55))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: pocket3, modelId: nil, rsdkDeviceId: 0xFF55))
        let action5 = CameraModel.resolve(modelId: 0x0015, name: "Osmo Action 5 Pro")
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: action5, modelId: 0x0015, rsdkDeviceId: 0xFF55))

        // Xtra rebadges sharing BLE modelId 0x0015 MUST be refused.
        let xtraEdgePro = CameraModel.resolve(modelId: 0x0015, name: "Xtra Edge Pro", brand: .xtra)
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: xtraEdgePro, modelId: 0x0015))
        #expect(!DJIRSDKHighlightGate.supportsRSDKHighlightMirror(model: xtraEdgePro, modelId: 0x0015, rsdkDeviceId: 0xFF44))
    }

    @Test("CRITICAL SAFETY GATE: 0x00/0x11 strictly refuses stopped, unknown, disconnected, stale, stop-pending, playback, photo, and conflicting models")
    func rsdkHighlightSafetyGateRefusals() {
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let tNow = MonotonicInstant(.seconds(100))
        let freshAt = MonotonicInstant(.seconds(99.5))

        // Stopped MUST be refused (short QS switches shooting modes when idle!).
        let stoppedCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .stopped,
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: stoppedCtx, seq: 1) == .failure(.recordingStateStopped))

        // Unknown recording state MUST be refused.
        let unknownCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .unknown,
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: unknownCtx, seq: 1) == .failure(.recordingStateUnknown))

        // Disconnected Action 6 with fresh .recording telemetry MUST be refused.
        let disconnectedCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: false,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: disconnectedCtx, seq: 1) == .failure(.disconnected))

        // Stale recording telemetry (> 1.5 s) MUST be refused.
        let staleCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(98.0)),
            now: tNow,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: staleCtx, seq: 1) == .failure(.staleRecordingTelemetry))

        // Missing or future telemetry timestamps MUST be refused.
        let missingTelCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: nil,
            now: tNow,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: missingTelCtx, seq: 1) == .failure(.staleRecordingTelemetry))

        let futureTelCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(101.0)),
            now: tNow,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: futureTelCtx, seq: 1) == .failure(.staleRecordingTelemetry))

        // Stop pending, playback, and Photo mode MUST be refused.
        let stopPendingCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            stopPending: true,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: stopPendingCtx, seq: 1) == .failure(.stopPending))

        let playbackCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            isInPlaybackMode: true,
            shootingMode: .video
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: playbackCtx, seq: 1) == .failure(.inPlaybackMode))

        let photoCtx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            shootingMode: .photo
        )
        #expect(DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: photoCtx, seq: 1) == .failure(.unsupportedShootingMode(.photo)))

        // Conflicting Pocket 3 + Action 6 rsdkDeviceId and Xtra Edge Pro MUST be refused with zero bytes.
        let conflictingPocket3Ctx = DJIRSDKHighlightSafetyContext(
            model: CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3"),
            modelId: 0x0020,
            rsdkDeviceId: 0xFF55,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            shootingMode: .video
        )
        let conflictRes = DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: conflictingPocket3Ctx, seq: 1)
        let isConflictUnsupported: Bool = {
            if case .failure(.unsupportedModel) = conflictRes { return true }
            return false
        }()
        #expect(isConflictUnsupported)

        let xtraCtx = DJIRSDKHighlightSafetyContext(
            model: CameraModel.resolve(modelId: 0x0015, name: "Xtra Edge Pro", brand: .xtra),
            modelId: 0x0015,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 30),
            lastRecordingTelemetryAt: freshAt,
            now: tNow,
            shootingMode: .video
        )
        let xtraRes = DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: xtraCtx, seq: 1)
        let isXtraUnsupported: Bool = {
            if case .failure(.unsupportedModel) = xtraRes { return true }
            return false
        }()
        #expect(isXtraUnsupported)
    }

    @Test("Gated 0x00/0x11 emits exact 22-byte 0xAA frame with payload 02 01 00 00 when positively confirmed recording")
    func rsdkHighlightFrameEncodingWhenConfirmedRecording() {
        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let tNow = MonotonicInstant(.seconds(100))
        let ctx = DJIRSDKHighlightSafetyContext(
            model: action6,
            modelId: 0x0018,
            isConnected: true,
            recordingState: .recording(elapsedSeconds: 18),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.2)),
            now: tNow,
            shootingMode: .video
        )

        let built = DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: ctx, seq: 0x0007)
        guard case .success(let wire) = built else {
            Issue.record("Expected gated highlight bytes, got: \(built)")
            return
        }

        #expect(wire.count == 22)
        #expect(wire[0] == 0xAA)
        #expect(wire[1] == 0x16 && wire[2] == 0x00) // ver 0, total length 22
        #expect(wire[3] == 0x00) // cmdType: command, no response expected
        #expect(wire[4] == 0x00) // unencrypted
        #expect(wire[8] == 0x07 && wire[9] == 0x00) // seq 7 LE
        #expect(wire[12] == 0x00 && wire[13] == 0x11) // cmdSet 0x00, cmdId 0x11
        #expect(Array(wire[14..<18]) == [0x02, 0x01, 0x00, 0x00])

        let decoded = DJIRSDKCodec.decode(wire)
        guard case .success(let frame) = decoded else {
            Issue.record("Failed to round-trip decode 0x00/0x11 frame: \(decoded)")
            return
        }
        #expect(frame.cmdSet == 0x00)
        #expect(frame.cmdId == 0x11)
        #expect(frame.cmdType == 0x00)
        #expect(frame.seq == 7)
        #expect(frame.payload == [0x02, 0x01, 0x00, 0x00])
    }

    @Test("DJIRSDKHighlightMirrorCoordinator evaluates synchronously at BLE enqueue, isolates refusals/errors, and refuses if recording stops before delayed dispatch")
    @MainActor
    func mirrorCoordinatorAtomicGateAndBestEffortIsolation() async {
        let nowInstant = MonotonicInstant(.seconds(100))
        let coordinator = DJIRSDKHighlightMirrorCoordinator(now: { nowInstant })

        let action6 = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let action5 = CameraModel.resolve(modelId: 0x0015, name: "Osmo Action 5 Pro")
        let pocket3 = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")

        let rollingTarget = SpyRSDKHighlightTarget(
            nickname: "Action 6 Rolling",
            model: action6,
            modelId: 0x0018,
            recordingState: .recording(elapsedSeconds: 45),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.5))
        )
        let stoppedTarget = SpyRSDKHighlightTarget(
            nickname: "Action 5 Idle",
            model: action5,
            modelId: 0x0015,
            recordingState: .stopped,
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.5))
        )
        let disconnectedTarget = SpyRSDKHighlightTarget(
            nickname: "Action 6 Offline",
            model: action6,
            modelId: 0x0018,
            isConnected: false,
            recordingState: .recording(elapsedSeconds: 45),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.5))
        )
        let failingBLETarget = SpyRSDKHighlightTarget(
            nickname: "Action 5 Failing BLE",
            model: action5,
            modelId: 0x0015,
            recordingState: .recording(elapsedSeconds: 45),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.5))
        )
        failingBLETarget.sendError = SimulatedBLEWriteError()
        let pocketTarget = SpyRSDKHighlightTarget(
            nickname: "Pocket 3",
            model: pocket3,
            modelId: 0x0020,
            recordingState: .recording(elapsedSeconds: 45),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.5))
        )

        let cue = ShowCueMarker.makeTyped(
            type: .highlight,
            timestampUTC: Date(timeIntervalSince1970: 1_785_080_526),
            elapsedSeconds: 45,
            label: "Highlight 1"
        )
        let results = coordinator.mirrorCue(
            cue,
            to: [rollingTarget, stoppedTarget, disconnectedTarget, failingBLETarget, pocketTarget]
        )
        #expect(results.count == 5)
        #expect(results[0].status == .sent(seq: 1, byteCount: 22))
        #expect(rollingTarget.transmittedFrames.count == 1)
        #expect(results[1].status == .refused(.recordingStateStopped))
        #expect(stoppedTarget.transmittedFrames.isEmpty)
        #expect(results[2].status == .refused(.disconnected))
        #expect(disconnectedTarget.transmittedFrames.isEmpty)
        let isTransportFailed: Bool = {
            if case .transportFailed = results[3].status { return true }
            return false
        }()
        #expect(isTransportFailed)
        let isPocketRefused: Bool = {
            if case .refused(.unsupportedModel) = results[4].status { return true }
            return false
        }()
        #expect(isPocketRefused)
        #expect(pocketTarget.transmittedFrames.isEmpty)

        // Delayed dispatch where recording stops before mirrorCue runs MUST emit ZERO bytes.
        let lateTarget = SpyRSDKHighlightTarget(
            nickname: "Action 6 Stopped Before Dispatch",
            model: action6,
            modelId: 0x0018,
            recordingState: .recording(elapsedSeconds: 45),
            lastRecordingTelemetryAt: MonotonicInstant(.seconds(99.5))
        )
        let delayedTask = Task { @MainActor in
            await Task.yield()
            return coordinator.mirrorCue(cue, to: [lateTarget])
        }
        // Recording stops before the scheduled mirror executes.
        lateTarget.recordingState = .stopped
        let lateResults = await delayedTask.value
        #expect(lateResults.count == 1)
        #expect(lateResults[0].status == .refused(.recordingStateStopped))
        #expect(lateTarget.transmittedFrames.isEmpty)

        // Non-highlight cue types (e.g. .badTake) are skipped cleanly with zero transmissions.
        let badTakeCue = ShowCueMarker.makeTyped(
            type: .badTake,
            timestampUTC: Date(timeIntervalSince1970: 1_785_080_530),
            elapsedSeconds: 49,
            label: "Bad Take 1"
        )
        let skipped = coordinator.mirrorCue(badTakeCue, to: [rollingTarget])
        #expect(skipped.count == 1)
        #expect(skipped[0].status == .skippedCueType(.badTake))
        #expect(rollingTarget.transmittedFrames.count == 1)
    }

    // MARK: - DUML 0x02/0xFF Highlight Readback (PullHighLightAction)

    @Test("0x02/0xFF PullHighLightAction request and reply decode match exact byte offsets (count @13, first mark @16, stride 5)")
    func pullHighlightRequestAndDecode() {
        let handle: UInt32 = 0x1234_5678
        let request = DJIHighlightReadbackCodec.encodePullHighlightsRequest(handle: handle, seq: 0x0042)
        #expect(request.sender == 0x02)
        #expect(request.receiver == 0x01)
        #expect(request.flags == 0x40)
        #expect(request.cmdSet == 0x02)
        #expect(request.cmdId == 0xFF)
        #expect(highlightHex(request.payload) == "402f00010b000000785634120000")

        // Reply with 2 marks: 4000 ms (0x00000FA0 -> a0 0f 00 00) and 7000 ms (0x00001B58 -> 58 1b 00 00).
        // Layout:
        //  [0]     00             status OK
        //  [1..4]  40 2f 00 01    header
        //  [5..8]  10 00 00 00    len (u32-LE = 16 = 6 + 2*5)
        //  [9..12] 78 56 34 12    handle (u32-LE)
        //  [13]    02             count = 2
        //  [14]    00             reserved
        //  [15..19] 00 a0 0f 00 00  mark 0 (4000 ms, u32-LE at bytes 16..19)
        //  [20..24] 00 58 1b 00 00  mark 1 (7000 ms, u32-LE at bytes 21..24)
        let replyPayload = highlightBytesFromHex(
            "00 40 2f 00 01 10 00 00 00 78 56 34 12 02 00 00 a0 0f 00 00 00 58 1b 00 00"
        )
        let replyFrame = Duml.Frame(
            sender: 0x01,
            receiver: 0x02,
            seq: 0x0042,
            flags: 0xC0,
            cmdSet: 0x02,
            cmdId: 0xFF,
            payload: replyPayload
        )

        let decoded = DJIHighlightReadbackCodec.decodePullHighlightsReply(
            replyFrame,
            expectedHandle: handle,
            expectedSeq: 0x0042
        )
        let expected = DJIClipHighlights(
            handle: handle,
            declaredLength: 0x10,
            marks: [
                DJIClipHighlightMark(startTimeMilliseconds: 4_000),
                DJIClipHighlightMark(startTimeMilliseconds: 7_000),
            ]
        )
        #expect(decoded == .highlights(expected))
        #expect(expected.marks[0].startTimeSeconds == 4.0)
        #expect(expected.marks[1].startTimeSeconds == 7.0)

        // Bridge to ShowCueMarker produces ranged .highlight cues with clamped start >= 0.
        let clipStart = Date(timeIntervalSince1970: 1_785_080_526)
        let markers = expected.toShowCueMarkers(clipStartedAtUTC: clipStart, cameraNickname: "Action 6")
        #expect(markers.count == 2)
        #expect(markers[0].effectiveCueType == .highlight)
        #expect(markers[0].elapsedSeconds == 4.0)
        #expect(markers[0].rangeStartOffsetSeconds == 0.0)
        #expect(markers[0].rangeEndOffsetSeconds == 9.0)
        #expect(markers[1].elapsedSeconds == 7.0)
        #expect(markers[1].rangeStartOffsetSeconds == 0.0)
        #expect(markers[1].rangeEndOffsetSeconds == 12.0)

        // Zero-highlight reply (count = 0, 15 bytes) decodes cleanly as empty list.
        let zeroPayload = highlightBytesFromHex("00 40 2f 00 01 06 00 00 00 78 56 34 12 00 00")
        #expect(
            DJIHighlightReadbackCodec.decodePullHighlightsPayload(zeroPayload, expectedHandle: handle)
                == .highlights(DJIClipHighlights(handle: handle, declaredLength: 6, marks: []))
        )
    }

    @Test("0x02/0xFF decoder rejects handle mismatch, inconsistent declaredLength, wrong destination, truncated marks, bad signature, and firmware errors")
    func pullHighlightErrorCases() {
        let validTwoMarks = highlightBytesFromHex(
            "00 40 2f 00 01 10 00 00 00 78 56 34 12 02 00 00 a0 0f 00 00 00 58 1b 00 00"
        )
        #expect(
            DJIHighlightReadbackCodec.decodePullHighlightsPayload(validTwoMarks, expectedHandle: 0x0000_0001)
                == .handleMismatch(expected: 0x0000_0001, actual: 0x1234_5678)
        )

        // Declared length too small for 2 marks (0x06 < 16) MUST be rejected as malformed.
        var shortDeclaredLength = validTwoMarks
        shortDeclaredLength[5] = 0x06
        let shortLenResult = DJIHighlightReadbackCodec.decodePullHighlightsPayload(shortDeclaredLength)
        let isShortLenMalformed: Bool = {
            if case .malformed = shortLenResult { return true }
            return false
        }()
        #expect(isShortLenMalformed)

        // Declared length exceeding payload size (0x99 > 25) MUST be rejected as malformed.
        var hugeDeclaredLength = validTwoMarks
        hugeDeclaredLength[5] = 0x99
        let hugeLenResult = DJIHighlightReadbackCodec.decodePullHighlightsPayload(hugeDeclaredLength)
        let isHugeLenMalformed: Bool = {
            if case .malformed = hugeLenResult { return true }
            return false
        }()
        #expect(isHugeLenMalformed)

        // Wrong DUML destination (receiver != 0x02) MUST be rejected as unmatched.
        let wrongDestFrame = Duml.Frame(
            sender: 0x01,
            receiver: 0x08,
            seq: 0x0042,
            flags: 0xC0,
            cmdSet: 0x02,
            cmdId: 0xFF,
            payload: validTwoMarks
        )
        #expect(DJIHighlightReadbackCodec.decodePullHighlightsReply(wrongDestFrame, expectedHandle: 0x1234_5678, expectedSeq: 0x0042) == .unmatched)

        let truncatedMarks = Array(validTwoMarks.dropLast(2))
        let truncResult = DJIHighlightReadbackCodec.decodePullHighlightsPayload(truncatedMarks)
        let isTruncMalformed: Bool = {
            if case .malformed = truncResult { return true }
            return false
        }()
        #expect(isTruncMalformed)

        var badSignature = validTwoMarks
        badSignature[1] = 0x41
        let badSigResult = DJIHighlightReadbackCodec.decodePullHighlightsPayload(badSignature)
        let isBadSigMalformed: Bool = {
            if case .malformed = badSigResult { return true }
            return false
        }()
        #expect(isBadSigMalformed)

        #expect(DJIHighlightReadbackCodec.decodePullHighlightsPayload([0xE0]) == .unsupportedByFirmware)
        let rejectedRes = DJIHighlightReadbackCodec.decodePullHighlightsPayload([0xD9])
        let isRejectedD9: Bool = {
            if case .rejected(let code, _) = rejectedRes { return code == 0xD9 }
            return false
        }()
        #expect(isRejectedD9)
    }

    @Test("DJIStationHighlightReadbackClient pulls 0x02/0xFF only when confirmed stopped and refuses while recording or unknown")
    @MainActor
    func stationHighlightReadbackIdleOnly() async {
        let host = "192.168.8.230"
        let handle: UInt32 = 0x0000_0042
        let transport = HighlightTestTransport()
        transport.responder = { _, seq, frame, onFrame in
            if frame.cmdSet == 0x02 && frame.cmdId == 0xFF {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: 0x01,
                        receiver: 0x02,
                        seq: seq,
                        flags: 0xC0,
                        cmdSet: 0x02,
                        cmdId: 0xFF,
                        payload: highlightBytesFromHex("00 40 2f 00 01 0b 00 00 00 42 00 00 00 01 00 00 a0 0f 00 00")
                    ))
                }
            }
        }

        let camera = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: host
        )
        let session = DJIStationSession(
            camera: camera,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(200))
        )
        await session.connect(explicitHost: host, allowBLEFallback: false)
        let dlHandle = transport.handlesByHost[host]!
        dlHandle.sentFrames.removeAll()

        let client = DJIStationHighlightReadbackClient(session: session, timeout: .milliseconds(200))

        // Unknown recording state -> refused with zero frames sent.
        #expect(await client.pullHighlights(handle: handle) == .unmatched)
        #expect(dlHandle.sentFrames.isEmpty)

        // Confirmed recording -> refused with zero frames sent.
        transport.onFrameByHost[host]?(makeHighlightStatusFrame(recording: true))
        #expect(await client.pullHighlights(handle: handle) == .unmatched)
        #expect(dlHandle.sentFrames.isEmpty)

        // Confirmed stopped -> sends 0x02/0xFF and decodes 4000 ms mark.
        transport.onFrameByHost[host]?(makeHighlightStatusFrame(recording: false))
        let ok = await client.pullHighlights(handle: handle)
        #expect(dlHandle.sentFrames.count == 1)
        #expect(ok == .highlights(DJIClipHighlights(
            handle: handle,
            declaredLength: 0x0B,
            marks: [DJIClipHighlightMark(startTimeMilliseconds: 4_000)]
        )))
    }
}
