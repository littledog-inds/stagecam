import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(CoreVideo)
import CoreVideo
#endif
@testable import StageCamKit

private final class Issue105TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var milliseconds: Int64 = 100_000

    func now() -> MonotonicInstant {
        lock.withLock { MonotonicInstant(.milliseconds(milliseconds)) }
    }

    func advance(seconds: Int64) {
        lock.withLock { milliseconds += seconds * 1_000 }
    }

    func advance(milliseconds delta: Int64) {
        lock.withLock { milliseconds += delta }
    }
}

private final class Issue105FakeWarmDecoder: WarmVideoDecoding, @unchecked Sendable {
    private let lock = NSLock()
    var onDeliverOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onFirstOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onDecodeError: (@MainActor @Sendable (Int32) -> Void)?

    private var _presenting = false
    private var _resetCount = 0
    private var _submitted: [LiveVideoFrameParser.ParsedAccessUnit] = []

    var resetCount: Int { lock.withLock { _resetCount } }
    var submitted: [LiveVideoFrameParser.ParsedAccessUnit] { lock.withLock { _submitted } }

    func setPresenting(_ active: Bool) {
        lock.withLock { _presenting = active }
    }

    func reset() {
        lock.withLock { _resetCount += 1 }
    }

    func submit(_ parsed: LiveVideoFrameParser.ParsedAccessUnit) {
        lock.withLock { _submitted.append(parsed) }
    }

    @MainActor
    func emitFirstOutput(usingHardware: Bool = true) {
        onFirstOutput?(usingHardware)
    }

    @MainActor
    func emitOutput(presented: Bool = false) {
        onDeliverOutput?(presented)
    }
}

@MainActor
private final class Issue105TestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var startLiveViewCount = 0
    var recoverStalledCount = 0
    var stopLiveViewCount = 0
    var keepaliveCount = 0
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    var onAccessUnit: (@MainActor ([UInt8]) -> Void)?
    var onDiscontinuity: (@MainActor () -> Void)?
    private var nextSeq: UInt16 = 0xC000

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
    func keepalive() { keepaliveCount += 1 }
    func close() { isClosed = true }

    func startLiveView(model: CameraModel) { startLiveViewCount += 1 }
    func recoverStalledLiveView(model: CameraModel) { recoverStalledCount += 1 }
    func stopLiveView(model: CameraModel) { stopLiveViewCount += 1 }
    func setVideoCallbacks(
        onAccessUnit: (@MainActor ([UInt8]) -> Void)?,
        onDiscontinuity: (@MainActor () -> Void)?
    ) {
        self.onAccessUnit = onAccessUnit
        self.onDiscontinuity = onDiscontinuity
    }
}

@MainActor
private final class Issue105TestTransport: DJIStationTransport {
    var handlesByHost: [String: Issue105TestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var customResponder: (@MainActor (UInt16, Duml.Frame, @escaping @MainActor (Duml.Frame) -> Void) -> Void)?
    var defaultReplyStatus: UInt8 = 0x00

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = Issue105TestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if let responder = self.customResponder {
                responder(seq, frame, onFrame)
                return
            }
            guard frame.cmdSet == 0x02 || frame.cmdSet == 0x04 else { return }
            let flags: UInt8 = frame.cmdSet == 0x04 ? Duml.flagAck80 : Duml.flagResponse
            let sender: UInt8 = frame.cmdSet == 0x04 ? 0x04 : Duml.rxCamera
            let status = self.defaultReplyStatus
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: sender,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: flags,
                    cmdSet: frame.cmdSet,
                    cmdId: frame.cmdId,
                    payload: [status]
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
        DJICommissionResult(verifiedHost: "192.168.8.200", stationIdentity: Data("id".utf8))
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeIssue105Status0280(
    recording: Bool = false,
    totalMB: UInt32 = 0,
    freeMB: UInt32 = 0,
    remainingSec: UInt32 = 0,
    shootingMode: UInt8 = ShootingMode.video.rawValue
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    func putU32(_ offset: Int, _ value: UInt32) {
        payload[offset] = UInt8(value & 0xFF)
        payload[offset + 1] = UInt8((value >> 8) & 0xFF)
        payload[offset + 2] = UInt8((value >> 16) & 0xFF)
        payload[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
    putU32(5, totalMB)
    putU32(9, freeMB)
    putU32(17, remainingSec)
    payload[57] = shootingMode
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

private func makeIssue105Storage02DC(
    sdTotalMB: UInt32,
    sdFreeMB: UInt32,
    internalTotalMB: UInt32? = nil,
    internalFreeMB: UInt32? = nil
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: internalTotalMB != nil ? 32 : 22)
    func putU32(_ offset: Int, _ value: UInt32) {
        payload[offset] = UInt8(value & 0xFF)
        payload[offset + 1] = UInt8((value >> 8) & 0xFF)
        payload[offset + 2] = UInt8((value >> 16) & 0xFF)
        payload[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
    putU32(6, sdTotalMB)
    putU32(10, sdFreeMB)
    if let it = internalTotalMB, let ifree = internalFreeMB {
        putU32(24, it)
        putU32(28, ifree)
    }
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 2,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0xDC,
        payload: payload
    )
}

private func makeIssue105Battery0D02(
    percent: UInt8 = 82,
    dockByte: UInt8,
    chargingByte: UInt8 = 0
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 34)
    let mv: UInt16 = 3920
    payload[1] = UInt8(mv & 0xFF)
    payload[2] = UInt8(mv >> 8)
    payload[20] = percent
    payload[27] = dockByte
    payload[32] = chargingByte
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 3,
        flags: 0x40,
        cmdSet: 0x0D,
        cmdId: 0x02,
        payload: payload
    )
}

private func makeIssue105ImageEffectWB(_ wb: WhiteBalance, colorByte: UInt8 = 0x00) -> Duml.Frame {
    var value = [UInt8](repeating: 0, count: 9)
    value[2] = colorByte
    value[4] = wb.mode.rawValue
    if wb.mode == .custom {
        let hundreds = UInt16(clamping: wb.kelvin / 100)
        value[5] = UInt8(hundreds & 0xFF)
        value[6] = UInt8(hundreds >> 8)
    }
    let tintBits = UInt16(bitPattern: Int16(clamping: wb.tint))
    value[7] = UInt8(tintBits & 0xFF)
    value[8] = UInt8(tintBits >> 8)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 4,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: "cam_image_effect", value: value)
    )
}

private func makeIssue105AnnexB(_ bytes: [UInt8]) -> [UInt8] { [0, 0, 0, 1] + bytes }
private func makeIssue105HEVCNAL(type: Int, payload: [UInt8] = [0xAA, 0xBB]) -> [UInt8] {
    [UInt8((type & 0x3F) << 1), 0x01] + payload
}

@Suite("Issue #105 Live Preview, VideoToolbox, Nano Dock & Operator Hints", .serialized)
struct Issue105PreviewTelemetryHintsTests {
    // MARK: - N27: Pocket 3 warm-prime budget reset after sustained healthy output

    @Test("N27: Pocket 3 warmPrimeAttempts resets after sustained healthy output but stays capped across rapid resets")
    @MainActor
    func pocket3WarmPrimeBudgetResetsAfterSustainedHealthyOutput() async throws {
        let clock = Issue105TestClock()
        let transport = Issue105TestTransport()
        let fakeDecoder = Issue105FakeWarmDecoder()
        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.160"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(10),
                staleLinkTimeout: .seconds(600),
                warmPrimeBudgetResetWindow: .seconds(10)
            ),
            now: { clock.now() },
            logStore: nil,
            warmDecoderFactory: { fakeDecoder }
        )

        await session.connect(explicitHost: "192.168.8.160", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.160"])
        transport.onFrameByHost["192.168.8.160"]?(makeIssue105Status0280(recording: false))

        // Helper to wait for keepalive to run at least 2 ticks.
        func waitKeepaliveTicks(_ count: Int = 2) async {
            let target = handle.keepaliveCount + count
            for _ in 0..<80 where handle.keepaliveCount < target {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Prime 1/3 -> brief single frame -> immediate discontinuity reset (must NOT reset budget).
        await waitKeepaliveTicks(2)
        #expect(handle.startLiveViewCount == 1)
        #expect(session.currentWarmPrimeAttempts == 1)
        fakeDecoder.emitFirstOutput(usingHardware: true)
        clock.advance(seconds: 2)
        fakeDecoder.emitOutput(presented: false)
        session.liveVideo.noteDiscontinuity()

        // Prime 2/3 after 8 s cooldown -> single frame followed by 15 s silence (NO sustained frames).
        clock.advance(seconds: 9)
        await waitKeepaliveTicks(2)
        #expect(handle.startLiveViewCount == 2)
        #expect(session.currentWarmPrimeAttempts == 2)
        fakeDecoder.emitFirstOutput(usingHardware: true)
        // Advance 15 s without emitting another frame: hidden stall must re-arm without resetting budget.
        clock.advance(seconds: 15)
        await waitKeepaliveTicks(2)
        #expect(handle.startLiveViewCount == 3)
        #expect(session.currentWarmPrimeAttempts == 3)

        // With 3/3 exhausted, another reset + 10 s wait must stay capped at 3 (no runaway loop).
        session.liveVideo.noteDiscontinuity()
        clock.advance(seconds: 10)
        await waitKeepaliveTicks(2)
        #expect(handle.startLiveViewCount == 3)
        #expect(session.currentWarmPrimeAttempts == 3)

        // Now deliver sustained healthy output spanning >= 10 s reset window!
        fakeDecoder.emitFirstOutput(usingHardware: true)
        clock.advance(seconds: 4)
        fakeDecoder.emitOutput(presented: false)
        #expect(session.currentWarmPrimeAttempts == 3)
        clock.advance(seconds: 4)
        fakeDecoder.emitOutput(presented: false)
        #expect(session.currentWarmPrimeAttempts == 3)
        clock.advance(seconds: 3)
        fakeDecoder.emitOutput(presented: false)
        // Sustained 11 s of healthy output resets warmPrimeAttempts back to 0!
        #expect(session.currentWarmPrimeAttempts == 0)

        // Trigger a subsequent reset after 8 s cooldown -> a 4th prime MUST succeed!
        session.liveVideo.noteDiscontinuity()
        clock.advance(seconds: 9)
        await waitKeepaliveTicks(2)
        #expect(handle.startLiveViewCount == 4)
        #expect(session.currentWarmPrimeAttempts == 1)

        session.disconnect()
    }

    // MARK: - N28: Stale-generation VideoToolbox callback isolation

    #if canImport(VideoToolbox) && canImport(AVFoundation) && canImport(CoreMedia) && canImport(CoreVideo)
    @Test("N28: WarmHardwareVideoDecoder ignores stale-generation takePendingPixelBuffer without clearing newer generation state")
    func warmHardwareDecoderIgnoresStaleGenerationTakeWithoutMutatingNewerState() throws {
        let decoder = WarmHardwareVideoDecoder()
        decoder.setPresenting(true)

        var pixelBuffer1: CVPixelBuffer?
        var pixelBuffer2: CVPixelBuffer?
        let status1 = CVPixelBufferCreate(
            kCFAllocatorDefault, 16, 16,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer1
        )
        let status2 = CVPixelBufferCreate(
            kCFAllocatorDefault, 32, 32,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixelBuffer2
        )
        #expect(status1 == kCVReturnSuccess)
        #expect(status2 == kCVReturnSuccess)
        let buf1 = try #require(pixelBuffer1)
        let buf2 = try #require(pixelBuffer2)

        let gen1 = decoder.currentGenerationForTesting
        decoder.enqueueDecodedPixelBufferForTesting(buf1, generation: gen1)

        // Reset bumps generation; gen2 decodes and schedules a newer pixel buffer.
        decoder.reset()
        let gen2 = decoder.currentGenerationForTesting
        #expect(gen2 != gen1)
        decoder.enqueueDecodedPixelBufferForTesting(buf2, generation: gen2)
        #expect(decoder.isPendingDeliveryScheduledForTesting)

        // Late MainActor callback for gen1 MUST return nil WITHOUT clearing gen2's buffer/flag!
        let staleResult = decoder.takePendingPixelBuffer(expectedGeneration: gen1)
        #expect(staleResult == nil)
        #expect(decoder.isPendingDeliveryScheduledForTesting)

        // Gen2's own callback MUST still receive buf2 cleanly!
        let freshResult = try #require(decoder.takePendingPixelBuffer(expectedGeneration: gen2))
        #expect(CVPixelBufferGetWidth(freshResult) == 32)
        #expect(!decoder.isPendingDeliveryScheduledForTesting)
    }
    #endif

    // MARK: - N29: Genuine AVC <-> HEVC codec switch resets parser & decoder together

    @Test("N29: Genuine AVC <-> HEVC codec switch resets LiveVideoFrameParser and WarmVideoDecoding together")
    @MainActor
    func codecSwitchResetsParserAndDecoderTogether() {
        let avcSPS: [UInt8] = [0x67, 0x42, 0x00, 0x1F]
        let avcPPS: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
        let avcIDR: [UInt8] = [0x65, 0x88, 0x84, 0x01]
        let avcP: [UInt8] = [0x41, 0x9A, 0x02]

        let hevcVPS = makeIssue105HEVCNAL(type: 32, payload: [0x01, 0x02])
        let hevcSPS = makeIssue105HEVCNAL(type: 33, payload: [0x03, 0x04])
        let hevcPPS = makeIssue105HEVCNAL(type: 34, payload: [0x05, 0x06])
        let hevcIRAP = makeIssue105HEVCNAL(type: 19, payload: [0x33, 0x44])
        let hevcTrail = makeIssue105HEVCNAL(type: 1, payload: [0x11, 0x22])

        // 1. Parser-level AVC -> HEVC -> AVC reset + corrupt mixed-NAL rejection.
        var parser = LiveVideoFrameParser()
        let firstAVC = parser.parse(makeIssue105AnnexB(avcSPS) + makeIssue105AnnexB(avcPPS) + makeIssue105AnnexB(avcIDR))
        #expect(firstAVC?.codec == .avc)
        #expect(!parser.awaitingKeyframe)

        // Corrupt AU mixing HEVC VPS + AVC SPS must NOT switch codec.
        #expect(parser.parse(makeIssue105AnnexB(hevcVPS) + makeIssue105AnnexB(avcSPS) + makeIssue105AnnexB(hevcIRAP)) == nil)
        #expect(parser.codec == .avc)

        // Genuine HEVC parameter-set-only AU switches codec, clears stale AVC SPS/PPS, and arms keyframe gate.
        #expect(parser.parse(makeIssue105AnnexB(hevcVPS) + makeIssue105AnnexB(hevcSPS) + makeIssue105AnnexB(hevcPPS)) == nil)
        #expect(parser.codec == .hevc)
        #expect(parser.awaitingKeyframe)
        #expect(parser.parse(makeIssue105AnnexB(hevcTrail)) == nil)

        // HEVC IRAP passes under the clean HEVC parameter sets.
        let hevcKey = parser.parse(makeIssue105AnnexB(hevcIRAP))
        #expect(hevcKey?.codec == .hevc)
        #expect(hevcKey?.isKeyframe == true)
        #expect(hevcKey?.parameterSets.vps == hevcVPS)

        // Switch back HEVC -> AVC in a single AU clears VPS and flags formatChanged.
        let backToAVC = parser.parse(makeIssue105AnnexB(avcSPS) + makeIssue105AnnexB(avcPPS) + makeIssue105AnnexB(avcIDR))
        #expect(backToAVC?.codec == .avc)
        #expect(backToAVC?.formatChanged == true)
        #expect(backToAVC?.parameterSets.vps == nil)
        #expect(parser.parse(makeIssue105AnnexB(avcP))?.codec == .avc)

        // 2. Controller-level warm decoder + parser reset together on genuine codec switch.
        let fakeDecoder = Issue105FakeWarmDecoder()
        let controller = LiveVideoStreamController(warmDecoderFactory: { fakeDecoder })
        var resetCallbacks = 0
        controller.onWarmDecoderReset = { resetCallbacks += 1 }
        controller.startWarmDecoding()
        controller.setPresentationActive(true)

        let avcAU = makeIssue105AnnexB(avcSPS) + makeIssue105AnnexB(avcPPS) + makeIssue105AnnexB(avcIDR)
        let hevcAU = makeIssue105AnnexB(hevcVPS) + makeIssue105AnnexB(hevcSPS) + makeIssue105AnnexB(hevcPPS) + makeIssue105AnnexB(hevcIRAP)

        #expect(controller.ingestAccessUnit(avcAU, at: .now()))
        fakeDecoder.emitFirstOutput(usingHardware: true)
        fakeDecoder.emitOutput(presented: true)
        #expect(controller.codecLabel == "AVC")
        #expect(controller.hasWarmDecodedOutput)
        #expect(controller.hasRenderedPicture)
        #expect(fakeDecoder.resetCount == 0)

        // Switch to HEVC -> resets warmDecoder & rendered flags BEFORE submitting HEVC AU.
        #expect(controller.ingestAccessUnit(hevcAU, at: .now()))
        #expect(controller.codecLabel == "HEVC")
        #expect(!controller.hasWarmDecodedOutput)
        #expect(!controller.hasRenderedPicture)
        #expect(fakeDecoder.resetCount == 1)
        #expect(resetCallbacks == 1)
        #expect(fakeDecoder.submitted.count == 2)
        #expect(fakeDecoder.submitted[0].codec == .avc)
        #expect(fakeDecoder.submitted[1].codec == .hevc)
        #expect(fakeDecoder.submitted[1].parameterSets.vps == hevcVPS)

        // Passive parameter-set latch switching back HEVC -> AVC also resets warm decoder.
        #expect(controller.latchParameterSetsOnly(makeIssue105AnnexB(avcSPS) + makeIssue105AnnexB(avcPPS)))
        #expect(controller.codecLabel == "AVC")
        #expect(fakeDecoder.resetCount == 2)
        #expect(resetCallbacks == 2)
    }

    // MARK: - N35: Model-gated Osmo Nano (0x0019) dock flag

    @Test("N35: 0x0D/0x02 @27 dock detection is gated strictly to Osmo Nano (0x0019); Action 6 0x20 reports no dock")
    @MainActor
    func nanoDockDetectionGatedStrictlyToOsmoNano() async {
        let transport = Issue105TestTransport()

        // 1. Action 6 (0x0018) with constant 0x20 byte at @27 MUST NOT report docked.
        let action6Cam = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.161"
        )
        let action6 = DJIStationSession(
            camera: action6Cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await action6.connect(explicitHost: "192.168.8.161", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.161"]?(makeIssue105Battery0D02(percent: 91, dockByte: 0x20))
        #expect(action6.telemetry.batteryPercent == 91)
        #expect(action6.rawCameraStatus.docked == false)
        #expect(action6.telemetry.isDocked == nil)
        action6.disconnect()

        // 2. Pocket 4 Pro (0x0022) with non-zero @27 MUST NOT report docked.
        let p4pCam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.162"
        )
        let p4p = DJIStationSession(
            camera: p4pCam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await p4p.connect(explicitHost: "192.168.8.162", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.162"]?(makeIssue105Battery0D02(percent: 88, dockByte: 0x20))
        #expect(p4p.rawCameraStatus.docked == false)
        #expect(p4p.telemetry.isDocked == nil)
        p4p.disconnect()

        // 3. Osmo Nano (0x0019) reports true on non-zero @27 and false on 0x00.
        let nanoCam = KitCamera(
            nickname: "Osmo Nano",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019,
            lastKnownHost: "192.168.8.163"
        )
        let nano = DJIStationSession(
            camera: nanoCam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await nano.connect(explicitHost: "192.168.8.163", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.163"]?(makeIssue105Battery0D02(percent: 76, dockByte: 0x01))
        #expect(nano.rawCameraStatus.docked == true)
        #expect(nano.telemetry.isDocked == true)

        transport.onFrameByHost["192.168.8.163"]?(makeIssue105Battery0D02(percent: 75, dockByte: 0x00))
        #expect(nano.rawCameraStatus.docked == false)
        #expect(nano.telemetry.isDocked == false)

        // Pure helper rejects mismatched modelId (0x0018 even with Nano name).
        let dockFrame = makeIssue105Battery0D02(percent: 80, dockByte: 0x20)
        #expect(DJIStationSession.decodeNanoDockState(
            fromBatteryFrame: dockFrame,
            modelId: 0x0018,
            model: CameraModel.resolve(modelId: 0x0018, name: "Osmo Nano")
        ) == nil)
        nano.disconnect()
    }

    // MARK: - N36: Independent storage capacity & remaining-record-time freshness

    @Test("N36: Storage capacity and remaining-record-time freshness expire independently")
    @MainActor
    func storageCapacityAndRemainingRecordTimeFreshnessAreIndependent() async {
        let clock = Issue105TestClock()
        let transport = Issue105TestTransport()
        let cam = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.164"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                storageTelemetryStaleTimeout: .seconds(10)
            ),
            now: { clock.now() },
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.164", allowBLEFallback: false)

        // 1. Initial 0x02/0x80 carries both capacity and remaining time.
        let t0 = clock.now()
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Status0280(
            recording: false,
            totalMB: 64_000,
            freeMB: 32_000,
            remainingSec: 1_800
        ))
        #expect(session.storageCapacityObservedAt == t0)
        #expect(session.recordRemainingTimeObservedAt == t0)
        #expect(session.telemetry.storageFreeMB == 32_000)
        #expect(session.telemetry.storageTotalMB == 64_000)
        #expect(session.telemetry.recordRemainingSeconds == 1_800)

        // 2. Advance 11 s and send capacity-only 0x02/0xDC -> capacity stays fresh, remaining time expires!
        clock.advance(seconds: 11)
        let t11 = clock.now()
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Storage02DC(sdTotalMB: 64_000, sdFreeMB: 31_000))
        #expect(session.storageCapacityObservedAt == t11)
        #expect(session.recordRemainingTimeObservedAt == nil)
        #expect(session.telemetry.storageFreeMB != nil)
        #expect(session.telemetry.recordRemainingSeconds == nil)

        // 3. Now send remaining-time-only 0x02/0x80 (total=0, free=0, remain=1720) after another 11 s ->
        //    remaining time is fresh while capacity expires independently!
        clock.advance(seconds: 11)
        let t22 = clock.now()
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Status0280(
            recording: false,
            totalMB: 0,
            freeMB: 0,
            remainingSec: 1_720
        ))
        #expect(session.storageCapacityObservedAt == nil)
        #expect(session.recordRemainingTimeObservedAt == t22)
        #expect(session.telemetry.storageFreeMB == nil)
        #expect(session.telemetry.storageTotalMB == nil)
        #expect(session.telemetry.recordRemainingSeconds == 1_720)

        // 4. Refresh capacity via 0x02/0xDC, then send blanked 0/0 playback 0x02/0xDC after 5 s ->
        //    blanked block MUST NOT bump storageCapacityObservedAt!
        clock.advance(seconds: 1)
        let t23 = clock.now()
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Storage02DC(sdTotalMB: 64_000, sdFreeMB: 30_000))
        #expect(session.storageCapacityObservedAt == t23)
        clock.advance(seconds: 5)
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Storage02DC(sdTotalMB: 0, sdFreeMB: 0))
        #expect(session.storageCapacityObservedAt == t23)

        session.disconnect()
        #expect(session.storageCapacityObservedAt == nil)
        #expect(session.recordRemainingTimeObservedAt == nil)
    }

    // MARK: - N14: Manual-IP DHCP reuse clears stale capability verification

    @Test("N14: Manual-IP replacement at an existing DHCP address clears stale capability verification and identity")
    @MainActor
    func manualIPReuseClearsStaleCapabilityVerification() async throws {
        let transport = Issue105TestTransport()
        let verifiedDate = Date(timeIntervalSince1970: 1_750_000_000)
        let bleID = UUID()
        let verifiedCam = KitCamera(
            nickname: "Old Pocket 3",
            role: "Center",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            bleIdentifier: bleID,
            bleAdvertisedName: "OsmoPocket3-1234",
            stationIdentity: Data("old-pocket3-identity".utf8),
            lastKnownHost: "192.168.8.170",
            capabilities: [
                .discover: .confirmed,
                .pair: .confirmed,
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
                .battery: .confirmed,
            ],
            firmwareWhenTested: "01.04.06.02",
            lastTestedAt: verifiedDate
        )
        let initialUnit = OwnedCameraUnit(
            id: verifiedCam.id,
            catalogModelID: "dji-osmo-pocket-3",
            modelNameFallback: "Osmo Pocket 3",
            nickname: "Old Pocket 3",
            bleIdentifier: bleID,
            lastSeenFirmware: "01.04.06.02",
            verifiedCapabilities: verifiedCam.capabilities,
            verifiedAt: verifiedDate,
            verifiedFirmware: "01.04.06.02"
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [verifiedCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: InMemoryGearInventoryStore(initial: GearInventory(units: [initialUnit])),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.kit.cameras.first?.isHardwareVerified == true)

        // Reuse DHCP IP 192.168.8.170 via manual IP for a different camera body.
        let addedOutcome = await store.addCameraByManualIP(
            host: "192.168.8.170",
            nickname: "New Action 6",
            role: "Side",
            modelName: "Osmo Action 6"
        )
        let outcome = try #require(addedOutcome)
        let replaced = outcome.camera
        #expect(replaced.id == verifiedCam.id)
        #expect(replaced.modelName == "Osmo Action 6")
        #expect(replaced.modelId == nil)
        #expect(replaced.bleIdentifier == nil)
        #expect(replaced.bleAdvertisedName == nil)
        #expect(replaced.stationIdentity == nil)
        #expect(!replaced.isHardwareVerified)
        #expect(replaced.capabilities[.startStopRecording] == nil)
        #expect(replaced.capabilities[.recordingState] == nil)
        #expect(replaced.capabilities[.battery] == nil)
        #expect(replaced.lastTestedAt == nil)
        #expect(replaced.firmwareWhenTested == nil)

        let unit = try #require(store.gearInventory.units.first(where: { $0.id == verifiedCam.id }))
        #expect(unit.verifiedCapabilities[.startStopRecording] == nil)
        #expect(unit.verifiedCapabilities[.recordingState] == nil)
        #expect(unit.verifiedAt == nil)
        #expect(unit.verifiedFirmware == nil)
        #expect(unit.lastSeenFirmware == nil)
        #expect(unit.bleIdentifier == nil)

        store.disconnectCamera(replaced.id)
    }

    // MARK: - N15: Nano 0xD6 record-start refusal hint

    @Test("N15: Osmo Nano 0xD6 record start refusal suggests checking USB cable; non-Nano bodies do not")
    @MainActor
    func nanoD6RecordStartRefusalSuggestsUSBCheck() async {
        let transport = Issue105TestTransport()
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: Duml.flagResponse,
                    cmdSet: 0x02,
                    cmdId: 0x02,
                    payload: [0xD6]
                ))
            }
        }

        let nanoCam = KitCamera(
            nickname: "Nano Cam",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019,
            lastKnownHost: "192.168.8.165",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let nano = DJIStationSession(
            camera: nanoCam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await nano.connect(explicitHost: "192.168.8.165", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.165"]?(makeIssue105Status0280(recording: false))

        let nanoOutcome = await nano.startRecording()
        if case .refused(let reason) = nanoOutcome {
            #expect(reason.contains("busy — check if USB cable is connected"))
            #expect(reason.contains("0xD6"))
        } else {
            Issue.record("Expected Nano 0xD6 refusal, got \(nanoOutcome)")
        }
        nano.disconnect()

        // Non-Nano (Action 6) receiving 0xD6 must NOT falsely blame a USB cable.
        let action6Reason = DJIStationSession.describeRecordRefusal(
            .other(0xD6),
            model: CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6"),
            modelId: 0x0018,
            isStart: true
        )
        #expect(!action6Reason.contains("USB"))

        // Nano stop refusal (isStart: false) must NOT blame USB start busyness either.
        let nanoStopReason = DJIStationSession.describeRecordRefusal(
            .other(0xD6),
            model: CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano"),
            modelId: 0x0019,
            isStart: false
        )
        #expect(!nanoStopReason.contains("USB"))
    }

    // MARK: - N19: Manual exposure 0xE3 Pro-mode hint

    @Test("N19: Manual exposure controls surface a Pro-mode hint on 0xE3 refusal and omit it for non-0xE3 codes")
    @MainActor
    func manualExposureE3SurfacesProModeHint() async {
        let transport = Issue105TestTransport()
        transport.defaultReplyStatus = 0xE3

        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.166"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.166", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.166"]?(makeIssue105Status0280(recording: false))

        // Manual exposure mode -> 0xE3 notes Pro mode.
        let manualModeE3 = await session.controls.setExposureMode(.manual)
        if case .refused(let msg) = manualModeE3 {
            #expect(msg.contains("Pro mode"))
            #expect(msg.contains("0xE3"))
        } else {
            Issue.record("Expected 0xE3 refusal for manual exposure mode, got \(manualModeE3)")
        }

        // ISO -> 0xE3 notes Pro mode.
        let isoE3 = await session.controls.setISO(.iso400)
        if case .refused(let msg) = isoE3 {
            #expect(msg.contains("Pro mode"))
            #expect(msg.contains("0xE3"))
        } else {
            Issue.record("Expected 0xE3 refusal for ISO, got \(isoE3)")
        }

        // EV -> 0xE3 notes Pro mode.
        let evE3 = await session.controls.setEVCompensation(EvComp(thirds: 3))
        if case .refused(let msg) = evE3 {
            #expect(msg.contains("Pro mode"))
            #expect(msg.contains("0xE3"))
        } else {
            Issue.record("Expected 0xE3 refusal for EV, got \(evE3)")
        }

        // Auto exposure mode -> 0xE3 does NOT falsely suggest Pro mode.
        let autoModeE3 = await session.controls.setExposureMode(.auto)
        if case .refused(let msg) = autoModeE3 {
            #expect(!msg.contains("Pro mode"))
        } else {
            Issue.record("Expected 0xE3 refusal for auto exposure mode, got \(autoModeE3)")
        }

        // Non-0xE3 (0xDF) on manual exposure mode does NOT suggest Pro mode.
        transport.defaultReplyStatus = 0xDF
        let manualModeDF = await session.controls.setExposureMode(.manual)
        if case .refused(let msg) = manualModeDF {
            #expect(!msg.contains("Pro mode"))
        } else {
            Issue.record("Expected 0xDF refusal, got \(manualModeDF)")
        }

        session.disconnect()
    }

    // MARK: - N20: Pocket 3 WB tint gated on readback

    @Test("N20: Pocket 3 WB tint requires WB readback before writing and confirms only when readback matches tint")
    @MainActor
    func pocket3WhiteBalanceTintGatedOnReadback() async throws {
        let transport = Issue105TestTransport()
        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.167"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.167", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.167"])
        transport.onFrameByHost["192.168.8.167"]?(makeIssue105Status0280(recording: false))
        handle.sentFrames.removeAll()

        // 1. Before any WB readback arrives on Pocket 3, non-zero tint is blocked with zero wire traffic.
        let blockedTint = await session.controls.setWhiteBalance(.custom(kelvin: 5600, tint: 15))
        if case .invalidParameter(let msg) = blockedTint {
            #expect(msg.contains("readback"))
        } else {
            Issue.record("Expected invalidParameter gating Pocket 3 tint before WB readback, got \(blockedTint)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Tint == 0 (Kelvin/Auto) is still permitted before WB readback and awaits readback.
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 5600, tint: 0)) == .acceptedAwaitingReadback)
        #expect(session.controlState.whiteBalance == nil)
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 5600, tint: 0))

        // 2. Establish WB readback (5600K, tint 0).
        transport.onFrameByHost["192.168.8.167"]?(makeIssue105ImageEffectWB(.custom(kelvin: 5600, tint: 0)))
        #expect(session.controlState.whiteBalance == .custom(kelvin: 5600, tint: 0))
        #expect(session.requestedControlState.whiteBalance == nil)

        // 3. Request tint +15 -> 0x00 ACK stays .acceptedAwaitingReadback (never falsely confirms tint!).
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 5600, tint: 15)) == .acceptedAwaitingReadback)
        #expect(session.controlState.whiteBalance?.tint == 0)
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 5600, tint: 15))

        // Async readback returns tint 0 (Pocket 3 ignored tint) -> controlState stays 0, controlError surfaces mismatch!
        transport.onFrameByHost["192.168.8.167"]?(makeIssue105ImageEffectWB(.custom(kelvin: 5600, tint: 0)))
        #expect(session.controlState.whiteBalance == .custom(kelvin: 5600, tint: 0))
        #expect(session.requestedControlState.whiteBalance == nil)
        #expect(session.controlError?.contains("tint 15") == true)

        // 4. Inline readback during ACK reporting tint 0 for a new Kelvin+tint request refuses cleanly!
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x2C else { return }
            Task { @MainActor in
                onFrame(makeIssue105ImageEffectWB(.custom(kelvin: 4200, tint: 0)))
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: Duml.flagResponse,
                    cmdSet: 0x02,
                    cmdId: 0x2C,
                    payload: [0x00]
                ))
            }
        }
        let inlineMismatch = await session.controls.setWhiteBalance(.custom(kelvin: 4200, tint: 20))
        if case .refused(let msg) = inlineMismatch {
            #expect(msg.contains("tint 20"))
        } else {
            Issue.record("Expected inline tint mismatch refusal on Pocket 3, got \(inlineMismatch)")
        }
        #expect(session.requestedControlState.whiteBalance == nil)
        #expect(session.controlState.whiteBalance == .custom(kelvin: 4200, tint: 0))

        // 5. Inline readback matching requested tint confirms cleanly!
        transport.customResponder = { seq, frame, onFrame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x2C else { return }
            Task { @MainActor in
                onFrame(makeIssue105ImageEffectWB(.custom(kelvin: 4200, tint: 10)))
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: Duml.flagResponse,
                    cmdSet: 0x02,
                    cmdId: 0x2C,
                    payload: [0x00]
                ))
            }
        }
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 4200, tint: 10)) == .confirmed)
        #expect(session.controlState.whiteBalance == .custom(kelvin: 4200, tint: 10))
        #expect(session.controlError == nil)

        session.disconnect()
    }

    // MARK: - N24: Unknown color profile retains prior zoom restriction until refreshed

    @Test("N24: Unknown color profile retains active D-Log2 zoom restriction until a known color profile refreshes it")
    @MainActor
    func unknownColorProfileRetainsPriorZoomRestriction() async {
        let transport = Issue105TestTransport()
        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.168"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            logStore: nil
        )
        await session.connect(explicitHost: "192.168.8.168", allowBLEFallback: false)

        // Enter D-Log2 -> zoom blocked.
        let dLog2Byte = ColorMode.dLog2.wireByte(for: session.resolvedModel)
        transport.onFrameByHost["192.168.8.168"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 10, flags: 0x00,
            cmdSet: 0x00, cmdId: 0x99,
            payload: SubscribePush.pack(name: "cam_image_effect", value: [0x00, 0x00, dLog2Byte, 0x00])
        ))
        #expect(session.opticalCaptureContext.colorProfile == .dLog2)
        #expect(session.supportedZoomStops.isEmpty)
        #expect(!(await session.setZoom(factor: 3.0)))

        // Unrecognized color byte -> colorModeLabel clears, yet D-Log2 zoom restriction MUST remain!
        transport.onFrameByHost["192.168.8.168"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 11, flags: 0x00,
            cmdSet: 0x00, cmdId: 0x99,
            payload: SubscribePush.pack(name: "cam_image_effect", value: [0x00, 0x00, 0xFE, 0x00])
        ))
        #expect(session.telemetry.colorModeLabel == nil)
        #expect(session.opticalCaptureContext.colorProfile == .dLog2)
        #expect(session.supportedZoomStops.isEmpty)
        #expect(!(await session.setZoom(factor: 3.0)))

        // Known Normal color profile refreshes context and restores full zoom stops.
        let normalByte = ColorMode.normal.wireByte(for: session.resolvedModel)
        transport.onFrameByHost["192.168.8.168"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 12, flags: 0x00,
            cmdSet: 0x00, cmdId: 0x99,
            payload: SubscribePush.pack(name: "cam_image_effect", value: [0x00, 0x00, normalByte, 0x00])
        ))
        #expect(session.telemetry.colorModeLabel == "Normal")
        #expect(session.opticalCaptureContext.colorProfile == .normal)
        #expect(session.supportedZoomStops == [1.0, 3.0, 6.0, 12.0, 18.0])

        session.disconnect()
    }
}
