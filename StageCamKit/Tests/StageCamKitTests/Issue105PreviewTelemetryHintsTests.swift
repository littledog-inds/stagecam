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

private final class Issue105KeepaliveGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var waiterOrder: [UUID] = []
    private var pendingPermits = 0

    func sleep(_ duration: Duration) async throws {
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let action: Int = lock.withLock {
                    if Task.isCancelled { return -1 }
                    if pendingPermits > 0 {
                        pendingPermits -= 1
                        return 1
                    }
                    waiters[waiterID] = cont
                    waiterOrder.append(waiterID)
                    return 0
                }
                if action == 1 {
                    cont.resume()
                } else if action == -1 {
                    cont.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let cancelled: CheckedContinuation<Void, Error>? = lock.withLock {
                waiterOrder.removeAll { $0 == waiterID }
                return waiters.removeValue(forKey: waiterID)
            }
            cancelled?.resume(throwing: CancellationError())
        }
    }

    @MainActor
    func stepTicks(_ count: Int, on handle: Issue105TestHandle) async {
        for _ in 0..<count {
            let before = handle.keepaliveCount
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                while !waiterOrder.isEmpty {
                    let nextID = waiterOrder.removeFirst()
                    if let cont = waiters.removeValue(forKey: nextID) {
                        return cont
                    }
                }
                pendingPermits += 1
                return nil
            }
            waiter?.resume()
            for attempt in 0..<400 where handle.keepaliveCount == before {
                if attempt < 20 {
                    await Task.yield()
                } else {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
        }
    }
}

@MainActor
private final class Issue105DummyPhoneTransport: PhoneCameraTransport {
    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}
    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor @Sendable (Data) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        throw PhoneCameraTransportError.transportUnavailable
    }
    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor @Sendable (Data) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        throw PhoneCameraTransportError.transportUnavailable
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
    inPlayback: Bool = false,
    totalMB: UInt32 = 0,
    freeMB: UInt32 = 0,
    remainingSec: UInt32 = 0,
    shootingMode: UInt8 = ShootingMode.video.rawValue
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    if inPlayback {
        payload[3] = 0x40
    }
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
        let keepaliveGate = Issue105KeepaliveGate()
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
            sleep: { try await keepaliveGate.sleep($0) },
            logStore: nil,
            warmDecoderFactory: { fakeDecoder }
        )

        await session.connect(explicitHost: "192.168.8.160", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.160"])
        transport.onFrameByHost["192.168.8.160"]?(makeIssue105Status0280(recording: false))

        // Prime 1/3 -> brief single frame -> immediate discontinuity reset (must NOT reset budget).
        await keepaliveGate.stepTicks(2, on: handle)
        #expect(handle.startLiveViewCount == 1)
        #expect(session.currentWarmPrimeAttempts == 1)
        fakeDecoder.emitFirstOutput(usingHardware: true)
        clock.advance(seconds: 2)
        fakeDecoder.emitOutput(presented: false)
        session.liveVideo.noteDiscontinuity()

        // Prime 2/3 after 8 s cooldown -> single frame followed by 15 s silence (NO sustained frames).
        clock.advance(seconds: 9)
        await keepaliveGate.stepTicks(2, on: handle)
        #expect(handle.startLiveViewCount == 2)
        #expect(session.currentWarmPrimeAttempts == 2)
        fakeDecoder.emitFirstOutput(usingHardware: true)
        // Advance 15 s without emitting another frame: hidden stall must re-arm without resetting budget.
        clock.advance(seconds: 15)
        await keepaliveGate.stepTicks(2, on: handle)
        #expect(handle.startLiveViewCount == 3)
        #expect(session.currentWarmPrimeAttempts == 3)

        // With 3/3 exhausted, another reset + 10 s wait must stay capped at 3 (no runaway loop).
        session.liveVideo.noteDiscontinuity()
        clock.advance(seconds: 10)
        await keepaliveGate.stepTicks(2, on: handle)
        #expect(handle.startLiveViewCount == 3)
        #expect(session.currentWarmPrimeAttempts == 3)

        // Codex Finding #6: Two isolated frames separated by >= 5 s (missed outage) MUST restart
        // the healthy window instead of resetting the warm-prime retry budget!
        fakeDecoder.emitFirstOutput(usingHardware: true)
        clock.advance(seconds: 12)
        fakeDecoder.emitOutput(presented: false)
        #expect(session.currentWarmPrimeAttempts == 3)

        // Codex Finding #5: Hidden stall clears hasWarmDecodedOutput; ordinary decoded output
        // resuming on the SAME VideoToolbox session (without another onFirstOutput) MUST restore
        // hasWarmDecodedOutput, clear warmNeedsPrime, and reset the budget after sustained output!
        clock.advance(seconds: 6)
        await keepaliveGate.stepTicks(2, on: handle)
        #expect(!session.liveVideo.hasWarmDecodedOutput)

        fakeDecoder.emitOutput(presented: false)
        #expect(session.liveVideo.hasWarmDecodedOutput)
        #expect(session.currentWarmPrimeAttempts == 3)
        clock.advance(seconds: 4)
        fakeDecoder.emitOutput(presented: false)
        #expect(session.currentWarmPrimeAttempts == 3)
        clock.advance(seconds: 4)
        fakeDecoder.emitOutput(presented: false)
        #expect(session.currentWarmPrimeAttempts == 3)
        clock.advance(seconds: 3)
        fakeDecoder.emitOutput(presented: false)
        // Sustained 11 s of continuous healthy output (< 5 s gaps) resets warmPrimeAttempts back to 0!
        #expect(session.currentWarmPrimeAttempts == 0)

        // Trigger a subsequent reset after 8 s cooldown -> a 4th prime MUST succeed!
        session.liveVideo.noteDiscontinuity()
        clock.advance(seconds: 9)
        await keepaliveGate.stepTicks(2, on: handle)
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

        // Corrupt AU mixing HEVC VPS + DIFFERENT AVC SPS must NOT switch codec OR overwrite cached AVC SPS/gate!
        let bogusAVCSPS: [UInt8] = [0x67, 0x64, 0x00, 0x28]
        let mixedUnit = makeIssue105AnnexB(hevcVPS) + makeIssue105AnnexB(bogusAVCSPS) + makeIssue105AnnexB(hevcIRAP)
        #expect(parser.parse(mixedUnit) == nil)
        #expect(parser.codec == .avc)
        #expect(parser.sps == avcSPS)
        #expect(!parser.awaitingKeyframe)
        let mixedLatched = parser.latchParameterSets(from: mixedUnit)
        #expect(!mixedLatched)
        #expect(parser.sps == avcSPS)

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

        // Codex Pass 2 #8: Mixed AU containing HEVC VPS + AVC P-slice (`0x41`, whose shifted bits
        // equal Hevc.vps == 32) MUST be rejected without overwriting cached HEVC VPS!
        let mixedHEVCAndAVCSlice = makeIssue105AnnexB(hevcVPS) + makeIssue105AnnexB(avcP) + makeIssue105AnnexB(hevcIRAP)
        #expect(parser.parse(mixedHEVCAndAVCSlice) == nil)
        let mixedHEVCLatched = parser.latchParameterSets(from: mixedHEVCAndAVCSlice)
        #expect(!mixedHEVCLatched)
        #expect(parser.vps == hevcVPS)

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

        // Codex Pass 2 #10: Short verified Nano battery frame (24 B, without @27) preserves both
        // `rawCameraStatus.docked` and `telemetry.isDocked` consistently.
        var shortNanoPayload = [UInt8](repeating: 0, count: 24)
        shortNanoPayload[20] = 75
        transport.onFrameByHost["192.168.8.163"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 9, flags: 0x40,
            cmdSet: 0x0D, cmdId: 0x02, payload: shortNanoPayload
        ))
        #expect(nano.telemetry.batteryPercent == 75)
        #expect(nano.rawCameraStatus.docked == true)
        #expect(nano.telemetry.isDocked == true)

        transport.onFrameByHost["192.168.8.163"]?(makeIssue105Battery0D02(percent: 75, dockByte: 0x00))
        #expect(nano.rawCameraStatus.docked == false)
        #expect(nano.telemetry.isDocked == false)

        // Pure helper rejects mismatched modelId (0x0018 even with Nano name) AND unverified
        // manual-IP "Osmo Nano" entries lacking hardware modelId == 0x0019 (Codex Finding #8).
        let dockFrame = makeIssue105Battery0D02(percent: 80, dockByte: 0x20)
        #expect(DJIStationSession.decodeNanoDockState(
            fromBatteryFrame: dockFrame,
            modelId: 0x0018,
            model: CameraModel.resolve(modelId: 0x0018, name: "Osmo Nano")
        ) == nil)
        #expect(DJIStationSession.decodeNanoDockState(
            fromBatteryFrame: dockFrame,
            modelId: nil,
            model: CameraModel.resolve(modelId: nil, name: "Osmo Nano")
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

        // Codex Pass 2 #6 & #7: A time-only 0x02/0x80 (0/0 capacity) before expiry MUST NOT
        // overwrite cached 32,000 MB with 0 (fake full card!), and an invalid partial capacity
        // (free > total) MUST NOT refresh storageCapacityObservedAt!
        clock.advance(seconds: 2)
        let t2 = clock.now()
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Status0280(
            recording: false,
            totalMB: 0,
            freeMB: 0,
            remainingSec: 1_795
        ))
        #expect(session.storageCapacityObservedAt == t0)
        #expect(session.recordRemainingTimeObservedAt == t2)
        #expect(session.telemetry.storageFreeMB == 32_000)
        #expect(session.telemetry.recordRemainingSeconds == 1_795)

        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Status0280(
            recording: false,
            totalMB: 64_000,
            freeMB: 99_999,
            remainingSec: 1_790
        ))
        #expect(session.storageCapacityObservedAt == t0)
        #expect(session.telemetry.storageFreeMB == 32_000)

        // 2. Advance 11 s and send capacity-only 0x02/0xDC -> stale aggregate 32,000 MB expires
        //    so fresh SD 31,000 MB is visible (Codex Finding #4), and remaining time expires independently!
        clock.advance(seconds: 11)
        let t11 = clock.now()
        transport.onFrameByHost["192.168.8.164"]?(makeIssue105Storage02DC(sdTotalMB: 64_000, sdFreeMB: 31_000))
        #expect(session.storageCapacityObservedAt == t11)
        #expect(session.recordRemainingTimeObservedAt == nil)
        #expect(session.telemetry.storageFreeMB == 31_000)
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

        // 5. Codex Finding #9: Inferred 0 s remaining time from a 0 MB full card MUST clear to nil
        //    when capacity expires on keepalive!
        let keepaliveGate = Issue105KeepaliveGate()
        let keepaliveSession = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(10),
                staleLinkTimeout: .seconds(600),
                storageTelemetryStaleTimeout: .seconds(10)
            ),
            now: { clock.now() },
            sleep: { try await keepaliveGate.sleep($0) },
            logStore: nil
        )
        await keepaliveSession.connect(explicitHost: "192.168.8.164", allowBLEFallback: false)
        if let kaHandle = transport.handlesByHost["192.168.8.164"] {
            transport.onFrameByHost["192.168.8.164"]?(makeIssue105Storage02DC(sdTotalMB: 64_000, sdFreeMB: 0))
            #expect(keepaliveSession.telemetry.storageFreeMB == 0)
            #expect(keepaliveSession.telemetry.recordRemainingSeconds == 0)

            clock.advance(seconds: 11)
            await keepaliveGate.stepTicks(2, on: kaHandle)
            #expect(keepaliveSession.telemetry.storageFreeMB == nil)
            #expect(keepaliveSession.telemetry.recordRemainingSeconds == nil)
        } else {
            Issue.record("Expected datalink handle for keepalive storage expiry test")
        }
        keepaliveSession.disconnect()

        session.disconnect()
        #expect(session.storageCapacityObservedAt == nil)
        #expect(session.recordRemainingTimeObservedAt == nil)
    }

    // MARK: - N14: Manual-IP DHCP reuse clears stale capability verification

    @Test("N14: Manual-IP DHCP reuse clears identity-free verification (persisted across reload), preserves BLE identity on distinct bodies, and isolates phone auth tokens")
    @MainActor
    func manualIPReuseClearsStaleCapabilityVerification() async throws {
        let transport = Issue105TestTransport()
        let verifiedDate = Date(timeIntervalSince1970: 1_750_000_000)

        // 1. Identity-free verified manual-IP camera replaced at the same DHCP address (same model)
        //    MUST clear capabilities AND persist cleared gearInventory even across store reload (Codex #10).
        let manualVerifiedCam = KitCamera(
            nickname: "Old Manual Pocket 3",
            role: "Center",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            stationIdentity: nil,
            lastKnownHost: "192.168.8.170",
            capabilities: [
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
                .battery: .confirmed,
            ],
            firmwareWhenTested: "01.04.06.02",
            lastTestedAt: verifiedDate
        )
        let initialManualUnit = OwnedCameraUnit(
            id: manualVerifiedCam.id,
            catalogModelID: "dji-osmo-pocket-3",
            modelNameFallback: "Osmo Pocket 3",
            nickname: "Old Manual Pocket 3",
            lastSeenFirmware: "01.04.06.02",
            verifiedCapabilities: manualVerifiedCam.capabilities,
            verifiedAt: verifiedDate,
            verifiedFirmware: "01.04.06.02"
        )
        let kitPersistence = InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [manualVerifiedCam]))
        let gearPersistence = InMemoryGearInventoryStore(initial: GearInventory(units: [initialManualUnit]))
        let store = StageControllerStore(
            transport: transport,
            phoneTransport: Issue105DummyPhoneTransport(),
            persistence: kitPersistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: gearPersistence,
            locationProvider: NullLocationTaggingProvider(),
            directSoftAPTransport: UnavailableDirectSoftAPTransport(),
            currentWiFiProvider: UnavailableCurrentWiFiNetworkProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.kit.cameras.first?.isHardwareVerified == true)

        let addedOutcome = await store.addCameraByManualIP(
            host: "192.168.8.170",
            nickname: "New Manual Pocket 3",
            role: "Side",
            modelName: "Osmo Pocket 3"
        )
        let outcome = try #require(addedOutcome)
        let replaced = outcome.camera
        #expect(replaced.id == manualVerifiedCam.id)
        #expect(!replaced.isHardwareVerified)
        #expect(replaced.capabilities[.startStopRecording] == nil)
        #expect(replaced.capabilities[.recordingState] == nil)
        #expect(replaced.capabilities[.battery] == nil)
        #expect(replaced.lastTestedAt == nil)
        #expect(replaced.firmwareWhenTested == nil)

        // Reload persisted gear inventory to confirm invalidation was saved to storage!
        let persistedInventory = try gearPersistence.load()
        let reloadedUnit = try #require(persistedInventory.units.first(where: { $0.id == manualVerifiedCam.id }))
        #expect(reloadedUnit.verifiedCapabilities[.startStopRecording] == nil)
        #expect(reloadedUnit.verifiedCapabilities[.recordingState] == nil)
        #expect(reloadedUnit.verifiedAt == nil)
        #expect(reloadedUnit.verifiedFirmware == nil)
        #expect(reloadedUnit.lastSeenFirmware == nil)
        store.disconnectCamera(replaced.id)

        // 2. BLE-commissioned camera with durable stationIdentity at 192.168.8.171:
        //    Manual-IP reuse of 192.168.8.171 MUST preserve the BLE camera's stationIdentity intact
        //    (releasing only its stale DHCP host) and create a separate unverified manual-IP entry (Codex #1).
        let bleID = UUID()
        let blePairedCam = KitCamera(
            nickname: "BLE Pocket 3",
            role: "Hero",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            bleIdentifier: bleID,
            bleAdvertisedName: "OsmoPocket3-1234",
            stationIdentity: Data("ble-pocket3-identity".utf8),
            lastKnownHost: "192.168.8.171",
            capabilities: [
                .discover: .confirmed,
                .pair: .confirmed,
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
            ],
            firmwareWhenTested: "01.04.06.02",
            lastTestedAt: verifiedDate
        )
        let bleStore = StageControllerStore(
            transport: transport,
            phoneTransport: Issue105DummyPhoneTransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [blePairedCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            directSoftAPTransport: UnavailableDirectSoftAPTransport(),
            currentWiFiProvider: UnavailableCurrentWiFiNetworkProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let manualAtReusedLease = try #require(await bleStore.addCameraByManualIP(
            host: "192.168.8.171",
            nickname: "Replacement Action 6",
            role: "Side",
            modelName: "Osmo Action 6"
        ))
        // Replacement gets a brand-new unverified entry; original BLE entry retains stationIdentity!
        #expect(manualAtReusedLease.camera.id != blePairedCam.id)
        #expect(!manualAtReusedLease.camera.isHardwareVerified)
        #expect(manualAtReusedLease.camera.stationIdentity == nil)
        #expect(manualAtReusedLease.camera.lastKnownHost == "192.168.8.171")
        let preservedBLE = try #require(bleStore.kit.cameras.first(where: { $0.id == blePairedCam.id }))
        #expect(preservedBLE.stationIdentity == Data("ble-pocket3-identity".utf8))
        #expect(preservedBLE.lastKnownHost == nil)
        bleStore.disconnectCamera(manualAtReusedLease.camera.id)

        // 3. Codex Finding #2: Manual-IP phone replacement MUST NOT inherit a previous phone's auth token.
        let phoneSecrets = InMemorySecretStore()
        let oldPhone = KitCamera(
            nickname: "Old Manual iPhone",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.172",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed],
            lastTestedAt: verifiedDate
        )
        let phoneStore = StageControllerStore(
            transport: transport,
            phoneTransport: Issue105DummyPhoneTransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [oldPhone])),
            secrets: phoneSecrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            directSoftAPTransport: UnavailableDirectSoftAPTransport(),
            currentWiFiProvider: UnavailableCurrentWiFiNetworkProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        phoneStore.savePhoneAuthToken("old-secret-passcode", for: oldPhone.id)
        #expect(phoneStore.loadPhoneAuthToken(for: oldPhone.id) == "old-secret-passcode")
        let phoneStoreWithTransport = StageControllerStore(
            transport: transport,
            phoneTransport: Issue105DummyPhoneTransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [oldPhone])),
            secrets: phoneSecrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            directSoftAPTransport: UnavailableDirectSoftAPTransport(),
            currentWiFiProvider: UnavailableCurrentWiFiNetworkProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let replacedPhone = try #require(await phoneStoreWithTransport.addPhoneCameraByManualIP(
            host: "192.168.8.172",
            nickname: "New iPhone",
            role: "Side",
            authToken: nil
        ))
        #expect(!replacedPhone.camera.isHardwareVerified)
        #expect(phoneStoreWithTransport.loadPhoneAuthToken(for: replacedPhone.camera.id) == nil)
        phoneStoreWithTransport.disconnectCamera(replacedPhone.camera.id)
        phoneStore.disconnectCamera(oldPhone.id)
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

        // 3. Request tint +15 at 5600K (tint-only change) -> 0x00 ACK stays .acceptedAwaitingReadback.
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 5600, tint: 15)) == .acceptedAwaitingReadback)
        #expect(session.controlState.whiteBalance?.tint == 0)
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 5600, tint: 15))

        // Codex Pass 2 #9: First delayed same-Kelvin push (5600K, tint 0) stays pending without false
        // refusal; a second persistent mismatched push confirms Pocket 3 ignored tint and surfaces error!
        transport.onFrameByHost["192.168.8.167"]?(makeIssue105ImageEffectWB(.custom(kelvin: 5600, tint: 0)))
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 5600, tint: 15))
        #expect(session.controlError == nil)

        transport.onFrameByHost["192.168.8.167"]?(makeIssue105ImageEffectWB(.custom(kelvin: 5600, tint: 0)))
        #expect(session.controlState.whiteBalance == .custom(kelvin: 5600, tint: 0))
        #expect(session.requestedControlState.whiteBalance == nil)
        #expect(session.controlError?.contains("tint 15") == true)

        // Codex Finding #11: Delayed pre-ACK readback carrying the PREVIOUS Kelvin (5600K, tint 0)
        // while a new request (4800K, tint 15) is pending MUST NOT clear requestedControlState or
        // report a false tint refusal; a subsequent matching readback confirms cleanly!
        #expect(await session.controls.setWhiteBalance(.custom(kelvin: 4800, tint: 15)) == .acceptedAwaitingReadback)
        #expect(session.controlError == nil)
        transport.onFrameByHost["192.168.8.167"]?(makeIssue105ImageEffectWB(.custom(kelvin: 5600, tint: 0)))
        #expect(session.requestedControlState.whiteBalance == .custom(kelvin: 4800, tint: 15))
        #expect(session.controlError == nil)
        transport.onFrameByHost["192.168.8.167"]?(makeIssue105ImageEffectWB(.custom(kelvin: 4800, tint: 15)))
        #expect(session.requestedControlState.whiteBalance == nil)
        #expect(session.controlState.whiteBalance == .custom(kelvin: 4800, tint: 15))
        #expect(session.controlError == nil)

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

    // MARK: - Issue #159: Pocket 3 mid-session stall recovery & safe manual refresh

    @Test("Issue #159: Pocket 3 mid-session stall after rendered picture re-primes 09/A8 on attempt 1, escalates to safe format poke on attempt 2, and supports manual refresh without dropping link")
    @MainActor
    func pocket3MidSessionStallRecoversAndSupportsSafeManualRefresh() async throws {
        let clock = Issue105TestClock()
        let keepaliveGate = Issue105KeepaliveGate()
        let transport = Issue105TestTransport()
        let fakeDecoder = Issue105FakeWarmDecoder()
        let host = "192.168.8.187"
        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: host
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(10),
                staleLinkTimeout: .seconds(600),
                firstPicturePokeSettleDuration: .milliseconds(1)
            ),
            now: { clock.now() },
            sleep: { duration in
                if duration == .milliseconds(10) {
                    try await keepaliveGate.sleep(duration)
                }
            },
            logStore: nil,
            warmDecoderFactory: { fakeDecoder }
        )

        func makeVideoFormatPush(_ resolution: VideoResolution, _ fps: VideoFrameRate) -> Duml.Frame {
            Duml.Frame(
                sender: Duml.rxCamera,
                receiver: Duml.senderApp,
                seq: 20,
                flags: 0x00,
                cmdSet: 0x00,
                cmdId: 0x99,
                payload: SubscribePush.pack(
                    name: "cam_video_param_v2",
                    value: [resolution.rawValue, fps.rawValue]
                )
            )
        }

        func makeCamCapFormats(_ formats: [VideoFormat]) -> Duml.Frame {
            var body: [UInt8] = [UInt8(formats.count)]
            for format in formats {
                body.append(format.resolution.rawValue)
                body.append(format.frameRate.rawValue)
                body.append(0x00)
            }
            let innerLen = UInt16(body.count)
            let value: [UInt8] = [0x01, UInt8(innerLen & 0xFF), UInt8(innerLen >> 8)] + body
            return Duml.Frame(
                sender: Duml.rxCamera,
                receiver: Duml.senderApp,
                seq: 21,
                flags: 0x00,
                cmdSet: 0x00,
                cmdId: 0x99,
                payload: SubscribePush.pack(name: CamCapVideoFormat.subscribeKey, value: value)
            )
        }

        await session.connect(explicitHost: host, allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost[host])
        let push = try #require(transport.onFrameByHost[host])

        session.setInlinePreviewEnabled(true)
        push(makeIssue105Status0280(recording: false))
        push(makeVideoFormatPush(.p4K, .fps30))
        push(makeCamCapFormats([
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))

        // Initial warmVT prime -> firstPicture rendered (hasRenderedPicture == true).
        await keepaliveGate.stepTicks(1, on: handle)
        #expect(handle.startLiveViewCount == 1)
        fakeDecoder.emitFirstOutput(usingHardware: true)
        fakeDecoder.emitOutput(presented: true)
        #expect(session.liveVideo.hasRenderedPicture == true)
        #expect(session.liveVideo.state == .streaming)
        #expect(fakeDecoder.resetCount == 0)

        // Advance 10 s with no further frames -> mid-session stall!
        // Attempt 1/2: resets warm VT and sends 09/A8 (receiver=0x41) via startLiveView, no format poke yet.
        clock.advance(seconds: 10)
        push(makeIssue105Status0280(recording: false))
        handle.sentFrames.removeAll()
        await keepaliveGate.stepTicks(1, on: handle)

        #expect(session.liveVideo.state == .stalled)
        #expect(session.currentLiveViewRecoveryAttempts == 1)
        #expect(handle.startLiveViewCount == 2)
        #expect(handle.recoverStalledCount == 0)
        #expect(fakeDecoder.resetCount == 1)
        let formatWritesAttempt1 = handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }
        #expect(formatWritesAttempt1.isEmpty)

        // Advance 9 s still stalled -> Attempt 2/2 escalates to safe idle format poke even after
        // hasRenderedPicture == true, sending kick (1080p30) + restore (4K30) + post-restore 09/A8!
        clock.advance(seconds: 9)
        push(makeIssue105Status0280(recording: false))
        await keepaliveGate.stepTicks(1, on: handle)

        #expect(session.currentLiveViewRecoveryAttempts == 2)
        #expect(fakeDecoder.resetCount == 2)
        let formatWritesAttempt2 = handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }
        #expect(formatWritesAttempt2.count == 2)
        #expect(formatWritesAttempt2[0].frame.payload.prefix(2) == [VideoResolution.p1080.rawValue, VideoFrameRate.fps30.rawValue])
        #expect(formatWritesAttempt2[1].frame.payload.prefix(2) == [VideoResolution.p4K.rawValue, VideoFrameRate.fps30.rawValue])
        #expect(handle.startLiveViewCount == 4)
        #expect(session.hasUnresolvedFormatPoke == true)
        // Manual refresh stays blocked while format restoration readback is still unresolved.
        #expect(session.canRefreshLivePreview == false)
        #expect(session.refreshLivePreviewIfSafe() == false)

        // Fresh cam_video_param_v2(4K30) resolves format poke -> manual refresh is safe again!
        push(makeVideoFormatPush(.p4K, .fps30))
        #expect(session.hasUnresolvedFormatPoke == false)
        #expect(session.canRefreshLivePreview == true)

        // Manual "Refresh Preview" resets recovery counters & warm VT, re-primes 09/A8, and keeps Wi-Fi link up!
        let refreshed = session.refreshLivePreviewIfSafe()
        #expect(refreshed == true)
        #expect(session.linkStatus.isConnected == true)
        #expect(handle.isClosed == false)
        #expect(session.liveVideo.state == .waitingForKeyframe)
        #expect(session.currentLiveViewRecoveryAttempts == 1)
        #expect(handle.startLiveViewCount == 5)
        #expect(fakeDecoder.resetCount == 3)

        // Immediate rapid double-tap within 2 s debounce is ignored cleanly.
        #expect(session.refreshLivePreviewIfSafe() == false)
        #expect(handle.startLiveViewCount == 5)

        // Once frames resume after refresh, state returns to .streaming and recovery counter resets to 0.
        fakeDecoder.emitFirstOutput(usingHardware: true)
        fakeDecoder.emitOutput(presented: true)
        #expect(session.liveVideo.state == .streaming)
        #expect(session.currentLiveViewRecoveryAttempts == 0)

        session.disconnect()
    }

    @Test("Issue #159: Pocket 3 mid-session stall recovery and manual refresh send ZERO commands while recording, unknown, or in playback")
    @MainActor
    func pocket3StallRecoveryAndManualRefreshBlockedWhileRecordingUnknownOrPlayback() async throws {
        let clock = Issue105TestClock()
        let keepaliveGate = Issue105KeepaliveGate()
        let transport = Issue105TestTransport()
        let fakeDecoder = Issue105FakeWarmDecoder()
        let host = "192.168.8.188"
        let cam = KitCamera(
            nickname: "Pocket 3 Safety",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: host
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(10),
                staleLinkTimeout: .seconds(15)
            ),
            now: { clock.now() },
            sleep: { duration in
                if duration == .milliseconds(10) {
                    try await keepaliveGate.sleep(duration)
                }
            },
            logStore: nil,
            warmDecoderFactory: { fakeDecoder }
        )

        await session.connect(explicitHost: host, allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost[host])
        let push = try #require(transport.onFrameByHost[host])

        session.setInlinePreviewEnabled(true)
        push(makeIssue105Status0280(recording: false))
        await keepaliveGate.stepTicks(1, on: handle)
        #expect(handle.startLiveViewCount == 1)
        fakeDecoder.emitFirstOutput(usingHardware: true)
        fakeDecoder.emitOutput(presented: true)
        #expect(session.liveVideo.state == .streaming)

        // 1. Confirmed RECORDING: stall is detected honestly, yet ZERO recovery or manual refresh commands fire!
        push(makeIssue105Status0280(recording: true))
        #expect(session.telemetry.recording.isConfirmedRecording == true)
        handle.sentFrames.removeAll()
        let startCountBeforeRec = handle.startLiveViewCount
        let resetCountBeforeRec = fakeDecoder.resetCount

        clock.advance(seconds: 10)
        push(makeIssue105Status0280(recording: true))
        await keepaliveGate.stepTicks(2, on: handle)

        #expect(session.liveVideo.state == .stalled)
        #expect(session.canRefreshLivePreview == false)
        #expect(session.refreshLivePreviewIfSafe() == false)
        #expect(handle.startLiveViewCount == startCountBeforeRec)
        #expect(handle.recoverStalledCount == 0)
        #expect(fakeDecoder.resetCount == resetCountBeforeRec)
        let formatWritesDuringRec = handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }
        #expect(formatWritesDuringRec.isEmpty)

        // 2. UNKNOWN recording telemetry (expired past staleLinkTimeout): ZERO commands & manual refresh blocked!
        clock.advance(seconds: 20)
        // Keep datalink alive with a battery frame so staleLinkTimeout expires 0x02/0x80 independently.
        push(makeIssue105Battery0D02(percent: 85, dockByte: 0x00))
        await keepaliveGate.stepTicks(2, on: handle)

        #expect(session.telemetry.recording == .unknown)
        #expect(session.canRefreshLivePreview == false)
        #expect(session.refreshLivePreviewIfSafe() == false)
        #expect(handle.startLiveViewCount == startCountBeforeRec)
        #expect(handle.recoverStalledCount == 0)
        #expect(fakeDecoder.resetCount == resetCountBeforeRec)

        // 3. Playback mode while stopped: ZERO commands & manual refresh blocked!
        push(makeIssue105Status0280(recording: false, inPlayback: true))
        await keepaliveGate.stepTicks(2, on: handle)

        #expect(session.isInPlaybackMode == true)
        #expect(session.canRefreshLivePreview == false)
        #expect(session.refreshLivePreviewIfSafe() == false)
        #expect(handle.startLiveViewCount == startCountBeforeRec)
        #expect(handle.recoverStalledCount == 0)

        session.disconnect()
    }
}
