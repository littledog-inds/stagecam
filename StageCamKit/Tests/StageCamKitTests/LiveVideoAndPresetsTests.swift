import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class VideoTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var startLiveViewCount = 0
    var recoverStalledCount = 0
    var stopLiveViewCount = 0
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    var onAccessUnit: (@MainActor ([UInt8]) -> Void)?
    var onDiscontinuity: (@MainActor () -> Void)?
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
private final class VideoTestTransport: DJIStationTransport {
    var handlesByHost: [String: VideoTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var replyStatusByCmdId: [UInt8: UInt8] = [0x18: 0x00, 0x42: 0x00, 0xB8: 0x00]
    var autoReplySettings = true
    var reachableHosts: Set<String>? = nil
    var commissionedOrder: [UUID] = []
    var commissionedHostsByID: [UUID: String] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool {
        if let reachableHosts { return reachableHosts.contains(host) }
        return true
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = VideoTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, self.autoReplySettings, frame.cmdSet == 0x02,
                  let status = self.replyStatusByCmdId[frame.cmdId]
            else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0xC0,
                    cmdSet: 0x02,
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
        commissionedOrder.append(camera.id)
        let host = commissionedHostsByID[camera.id]
        if let host {
            reachableHosts?.insert(host)
        }
        return DJICommissionResult(verifiedHost: host, stationIdentity: Data("id-\(camera.name)".utf8))
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeVideoStatusFrame(recording: Bool, shootingMode: UInt8 = 0x01) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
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

private func makeVideoFormatPushFrame(resolution: VideoResolution, frameRate: VideoFrameRate) -> Duml.Frame {
    let payload = SubscribePush.pack(
        name: "cam_video_param_v2",
        value: [resolution.rawValue, frameRate.rawValue]
    )
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 2,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

private func makeCamCapVideoFormatFrame(formats: [VideoFormat]) -> Duml.Frame {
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
        seq: 3,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: CamCapVideoFormat.subscribeKey, value: value)
    )
}

private func makeImageEffectColorPushFrame(_ color: ColorMode, model: CameraModel) -> Duml.Frame {
    Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 4,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: "cam_image_effect", value: [0x00, 0x00, color.wireByte(for: model)])
    )
}

private func makeZoomLensPushFrame(factor: Double) -> Duml.Frame {
    let pos = CamFov.lensPosition(for: factor)
    var value = [UInt8](repeating: 0, count: 16)
    value[14] = UInt8(pos & 0xFF)
    value[15] = UInt8(pos >> 8)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 5,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: "cam_lens_state", value: value)
    )
}

/// Minimal synthetic HEVC Annex-B NAL helpers (header byte = `(nalType << 1)`).
private func annexBNAL(_ bytes: [UInt8]) -> [UInt8] { [0, 0, 0, 1] + bytes }
private func hevcNAL(type: Int, payload: [UInt8] = [0xAA, 0xBB]) -> [UInt8] {
    [UInt8((type & 0x3F) << 1), 0x01] + payload
}

@Suite("v0.2.0 Live HEVC Mosaic, Thermal Policy, Presets & Live Zoom", .serialized)
struct LiveVideoAndPresetsTests {
    @Test("HEVC parser gates on parameter sets + BLA_W_LP/IDR keyframe, preserves param-only format changes, and skips Nano SEI")
    func hevcParserKeyframeGatingAndNanoSEI() {
        var parser = LiveVideoFrameParser()
        let vps = hevcNAL(type: 32, payload: [0x01, 0x02])
        let sps = hevcNAL(type: 33, payload: [0x03, 0x04])
        let pps = hevcNAL(type: 34, payload: [0x05, 0x06])
        let trail = hevcNAL(type: 1, payload: [0x11, 0x22])
        let blaKey = hevcNAL(type: 16, payload: [0x33, 0x44]) // Pocket 4 Pro BLA_W_LP

        // Leading inter-frame before parameter sets must drop.
        #expect(parser.parse(annexBNAL(trail)) == nil)

        // Parameter sets + trailing slice (non-IRAP) must still wait for keyframe.
        let nonKeyWithParams = annexBNAL(vps) + annexBNAL(sps) + annexBNAL(pps) + annexBNAL(trail)
        #expect(parser.parse(nonKeyWithParams) == nil)

        // Nano private SEI (0x06 0xF0 0x19 ... 0x80) embedded before BLA_W_LP keyframe is skipped cleanly.
        var nanoSEI = [UInt8](repeating: 0x00, count: 29)
        nanoSEI[0] = 0x06
        nanoSEI[1] = 0xF0
        nanoSEI[2] = 25
        nanoSEI[28] = 0x80
        let firstKeyAU = [0, 0, 1] + nanoSEI + annexBNAL(blaKey)
        let parsedKey = parser.parse(firstKeyAU)
        #expect(parsedKey != nil)
        #expect(parsedKey?.codec == .hevc)
        #expect(parsedKey?.isKeyframe == true)
        #expect(parsedKey?.vclNALs == [blaKey])

        // Length-prefixed HVCC bytes match 4-byte big-endian length + NAL payload.
        let hvcc = LiveVideoFrameParser.lengthPrefixedBytes(from: [blaKey])
        #expect(hvcc.prefix(4) == [0, 0, 0, UInt8(blaKey.count)])

        // Inter-frame succeeds in normal mode, drops in keyframeOnly mode.
        #expect(parser.parse(annexBNAL(trail), keyframeOnly: false)?.isKeyframe == false)
        #expect(parser.parse(annexBNAL(trail), keyframeOnly: true) == nil)

        // Parameter-set-only AU with changed SPS must re-arm awaitingKeyframe so next inter-frame drops!
        let newSPS = hevcNAL(type: 33, payload: [0x99, 0x88])
        #expect(parser.parse(annexBNAL(newSPS)) == nil)
        #expect(parser.awaitingKeyframe)
        #expect(parser.parse(annexBNAL(trail)) == nil)

        // Next IDR satisfies the keyframe gate under the new SPS.
        let idr = hevcNAL(type: 20, payload: [0x55, 0x66])
        let afterFormatChange = parser.parse(annexBNAL(idr))
        #expect(afterFormatChange?.isKeyframe == true)
        #expect(afterFormatChange?.parameterSets.sps == newSPS)
    }

    @Test("AVC parser detects H.264 SPS/PPS/IDR and gates inter-frames")
    func avcParserDetectionAndGating() {
        var parser = LiveVideoFrameParser()
        let sps: [UInt8] = [0x67, 0x42, 0x00, 0x1F]
        let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x01]
        let slice: [UInt8] = [0x41, 0x9A, 0x02]

        #expect(parser.parse(annexBNAL(slice)) == nil)
        let key = parser.parse(annexBNAL(sps) + annexBNAL(pps) + annexBNAL(idr))
        #expect(key?.codec == .avc)
        #expect(key?.isKeyframe == true)
        #expect(parser.parse(annexBNAL(slice))?.isKeyframe == false)
        #expect(parser.parse(annexBNAL(slice), keyframeOnly: true) == nil)
    }

    @Test("A12 thermal policy degrades streaming secondary pane safely, requires keyframe on recovery, and resets on deactivate")
    @MainActor
    func thermalPolicyAndOfflinePreviewSafety() async {
        #expect(PreviewThermalPolicy.policy(for: .nominal, paneIndex: 0) == .init(decodeEnabled: true, keyframeOnly: false))
        #expect(PreviewThermalPolicy.policy(for: .fair, paneIndex: 3) == .init(decodeEnabled: true, keyframeOnly: false))
        #expect(PreviewThermalPolicy.policy(for: .serious, paneIndex: 0) == .init(decodeEnabled: true, keyframeOnly: false))
        #expect(PreviewThermalPolicy.policy(for: .serious, paneIndex: 1) == .init(decodeEnabled: true, keyframeOnly: true))
        #expect(PreviewThermalPolicy.policy(for: .critical, paneIndex: 0) == .init(decodeEnabled: false, keyframeOnly: true))

        let transport = VideoTestTransport()
        let camHero = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let camSecondary = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.102")
        let camOffline = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.103")
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(
                initial: ShowKit(
                    showNetworkSSID: "SHOW",
                    cameras: [camHero, camSecondary, camOffline],
                    preferences: ControllerPreferences(autoShowInlinePreviewOnConnect: false)
                )
            ),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let heroSession = store.sessions[camHero.id]!
        let secondarySession = store.sessions[camSecondary.id]!
        let offlineSession = store.sessions[camOffline.id]!
        await heroSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await secondarySession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeVideoStatusFrame(recording: true))
        transport.onFrameByHost["192.168.8.102"]?(makeVideoStatusFrame(recording: true))

        store.setWoodstockPreviewActive(true)
        // Hard recording safety (N25): opening Woodstock while recording must attach UI presentation
        // WITHOUT firing `09/A8` `startLiveView` on Pocket 4 Pro or Pocket 3.
        #expect(transport.handlesByHost["192.168.8.101"]?.startLiveViewCount == 0)
        #expect(heroSession.liveVideo.state == .waitingForKeyframe)
        #expect(transport.handlesByHost["192.168.8.102"]?.startLiveViewCount == 0)
        #expect(secondarySession.liveVideo.isWarmDecodingActive)
        #expect(secondarySession.liveVideo.isPresentationActive)
        // Offline camera stays `.idle` (shows Offline instead of infinite spinner).
        #expect(offlineSession.liveVideo.state == .idle)

        // Feed valid HEVC keyframe + inter-frame into secondary pane (paneIndex = 1).
        let vps = hevcNAL(type: 32, payload: [0x01, 0x02])
        let sps = hevcNAL(type: 33, payload: [0x03, 0x04])
        let pps = hevcNAL(type: 34, payload: [0x05, 0x06])
        let idr = hevcNAL(type: 19, payload: [0x33, 0x44])
        let trail = hevcNAL(type: 1, payload: [0x11, 0x22])
        let keyAU = annexBNAL(vps) + annexBNAL(sps) + annexBNAL(pps) + annexBNAL(idr)
        let interAU = annexBNAL(trail)

        // Pure parser + controller enqueue on secondary pane under .nominal accepts keyframe & inter-frame.
        let secHandle = transport.handlesByHost["192.168.8.102"]!
        secHandle.onAccessUnit?(keyAU)
        // Queuing alone on a synthetic bitstream without a rendered picture must NOT confirm `.livePreview`.
        #expect(!secondarySession.liveVideo.hasRenderedPicture)
        #expect(secondarySession.camera.capabilities[.livePreview] != .confirmed)

        // Direct LiveVideoStreamController secondary-pane thermal recovery test:
        // verify .serious enters keyframeOnly and .serious -> .fair rejects inter-frames until next keyframe.
        let secondaryController = LiveVideoStreamController()
        secondaryController.activate()
        secondaryController.applyPolicy(PreviewThermalPolicy.policy(for: .nominal, paneIndex: 1))
        #expect(secondaryController.policy.keyframeOnly == false)
        // Enter .serious on pane 1 -> keyframeOnly = true.
        secondaryController.applyPolicy(PreviewThermalPolicy.policy(for: .serious, paneIndex: 1))
        #expect(secondaryController.policy.keyframeOnly == true)
        let dropsBeforeSeriousInter = secondaryController.droppedFrames
        #expect(!secondaryController.ingestAccessUnit(interAU, at: .now()))
        #expect(secondaryController.droppedFrames == dropsBeforeSeriousInter + 1)

        // Step down .serious -> .fair: inter-frame MUST still drop until a fresh keyframe resets the gate!
        secondaryController.applyPolicy(PreviewThermalPolicy.policy(for: .fair, paneIndex: 1))
        #expect(secondaryController.policy.keyframeOnly == false)
        let dropsAfterStepDown = secondaryController.droppedFrames
        #expect(!secondaryController.ingestAccessUnit(interAU, at: .now()))
        #expect(secondaryController.droppedFrames == dropsAfterStepDown + 1)

        // Decode failure resets picture evidence and enters .stalled.
        secondaryController.handleDecodeFailure()
        #expect(!secondaryController.hasRenderedPicture)
        #expect(secondaryController.state == .stalled)

        // Deactivate resets enqueued/decoded counters and rendered-picture evidence for next connection.
        secondaryController.deactivate()
        #expect(secondaryController.enqueuedFrames == 0)
        #expect(secondaryController.decodedFrames == 0)
        #expect(!secondaryController.hasRenderedPicture)
        #expect(secondaryController.state == .idle)

        // Critical thermal pauses preview decode without disconnecting or sending recordStop!
        store.applyThermalLevel(.critical)
        #expect(heroSession.liveVideo.state == .pausedForThermal)
        #expect(secondarySession.liveVideo.state == .pausedForThermal)
        #expect(heroSession.linkStatus.isConnected)
        let stopFrames = transport.handlesByHost["192.168.8.101"]?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        } ?? []
        #expect(stopFrames.isEmpty)

        store.setWoodstockPreviewActive(false)
        #expect(heroSession.liveVideo.state == .idle)
        #expect(transport.handlesByHost["192.168.8.101"]?.stopLiveViewCount == 0)
        heroSession.disconnect()
        secondarySession.disconnect()
    }

    @Test("Pre-roll presets await camera ACKs, serialize busy writes, and respect recording guards")
    @MainActor
    func preRollPresetsAndSerializationSafety() async throws {
        let transport = VideoTestTransport()
        let camIdle = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.101")
        let camRolling = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.102")
        let camNano = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.103")

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camIdle, camRolling, camNano])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let idleSession = store.sessions[camIdle.id]!
        let rollingSession = store.sessions[camRolling.id]!
        let nanoSession = store.sessions[camNano.id]!
        await idleSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await rollingSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        await nanoSession.connect(explicitHost: "192.168.8.103", allowBLEFallback: false)

        // Unknown recording state must block pre-roll preset.
        let dlogPreset = CameraPreset(name: "4K30 D-Log M", resolution: .p4K, frameRate: .fps30, colorMode: .dLogM)
        let unknownApplied = await idleSession.applyPreset(dlogPreset)
        #expect(!unknownApplied)

        // Mark camIdle & camNano stopped with advertised 4K30 format, camRolling recording.
        transport.onFrameByHost["192.168.8.101"]?(makeVideoStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.101"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
        ]))
        transport.onFrameByHost["192.168.8.102"]?(makeVideoStatusFrame(recording: true))
        transport.onFrameByHost["192.168.8.103"]?(makeVideoStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.103"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
        ]))

        // ACK-only responses place cameras in `pendingReadbackCameraNames` rather than prematurely
        // counting them as readback-confirmed in `appliedCameraNames`.
        let batch = await store.applyPresetToAllIdle(dlogPreset)
        #expect(batch.appliedCameraNames.isEmpty)
        #expect(batch.pendingReadbackCameraNames == ["Pocket 3", "Osmo Nano"])
        #expect(batch.skippedReasons.count == 1)
        #expect(batch.skippedReasons[0].contains("recording"))
        #expect(store.lastPresetOutcomeSucceeded == false)

        // Rejected color reply (0xE0) must fail applyPreset honestly instead of reporting applied.
        transport.replyStatusByCmdId[0x42] = 0xE0
        let rejectedColorApplied = await idleSession.applyPreset(dlogPreset)
        #expect(!rejectedColorApplied)
        #expect(idleSession.lastError?.contains("color profile failed") == true)
        transport.replyStatusByCmdId[0x42] = 0x00

        // Preset serialization: while applyPreset awaits its format reply, isCommandInFlight is true
        // so a second concurrent applyPreset is immediately refused (never interleaves writes).
        transport.autoReplySettings = false
        let initialSentCount = transport.handlesByHost["192.168.8.101"]?.sentFrames.count ?? 0
        let firstPresetTask = Task { @MainActor in
            await idleSession.applyPreset(dlogPreset)
        }
        for _ in 0..<100 where (transport.handlesByHost["192.168.8.101"]?.sentFrames.count ?? 0) == initialSentCount {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(idleSession.isCommandInFlight)
        let concurrentApplied = await idleSession.applyPreset(dlogPreset)
        #expect(!concurrentApplied)
        #expect(idleSession.lastError?.contains("busy") == true)
        // Reply to pending format + color frames so firstPresetTask completes cleanly.
        transport.autoReplySettings = true
        if let pending = transport.handlesByHost["192.168.8.101"]?.sentFrames.last {
            transport.onFrameByHost["192.168.8.101"]?(Duml.Frame(
                sender: Duml.rxCamera, receiver: Duml.senderApp, seq: pending.seq,
                flags: 0xC0, cmdSet: 0x02, cmdId: pending.frame.cmdId, payload: [0x00]
            ))
        }
        let firstPresetResult = await firstPresetTask.value
        #expect(firstPresetResult)
        #expect(!idleSession.isCommandInFlight)

        // Legacy ShowKit JSON without presets decodes default presets cleanly.
        let legacy = try JSONDecoder().decode(ShowKit.self, from: Data(#"{"showNetworkSSID":"SHOW","cameras":[]}"#.utf8))
        #expect(legacy.presets.count == CameraPreset.defaults.count)

        idleSession.disconnect()
        rollingSession.disconnect()
        nanoSession.disconnect()
    }

    @Test("Live zoom obeys DJICaptureCapabilityProfile mode and resolution ceilings")
    @MainActor
    func liveZoomCapabilityProfileLimits() async {
        let transport = VideoTestTransport()
        let camPocket3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.101")
        let camPocket4P = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.102")
        let camNano = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.103")

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camPocket3, camPocket4P, camNano])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let pocket3Session = store.sessions[camPocket3.id]!
        let pocket4PSession = store.sessions[camPocket4P.id]!
        let nanoSession = store.sessions[camNano.id]!
        await pocket3Session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await pocket4PSession.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        await nanoSession.connect(explicitHost: "192.168.8.103", allowBLEFallback: false)

        transport.onFrameByHost["192.168.8.101"]?(makeVideoStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeVideoStatusFrame(recording: true))
        transport.onFrameByHost["192.168.8.103"]?(makeVideoStatusFrame(recording: false))

        // Non-zoom body (Osmo Nano) refuses remote zoom cleanly without sending 0x02/0xB8.
        #expect(nanoSession.supportedZoomStops.isEmpty)
        let nanoZoom = await nanoSession.setZoom(factor: 2.0)
        #expect(!nanoZoom)

        // Pocket 3 at 4K caps zoom stops to [1, 2] per DJICaptureCapabilityProfile and clamps setZoom(4.0) to 2.0.
        // 0x00 ACK alone keeps requestedZoomFactor separate from camera-reported currentZoomFactor until readback.
        transport.onFrameByHost["192.168.8.101"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        #expect(pocket3Session.supportedZoomStops == [1.0, 2.0])
        let pocket3Zoom = await pocket3Session.setZoom(factor: 4.0)
        #expect(pocket3Zoom)
        #expect(pocket3Session.requestedControlState.zoomFactor == 2.0)
        #expect(!pocket3Session.hasReportedZoomFactor)
        transport.onFrameByHost["192.168.8.101"]?(makeZoomLensPushFrame(factor: 2.0))
        #expect(abs(pocket3Session.currentZoomFactor - 2.0) < 0.05)
        #expect(pocket3Session.requestedControlState.zoomFactor == nil)

        // Pocket 3 in SlowMo disables zoom completely (menus empty + setZoom rejected).
        transport.onFrameByHost["192.168.8.101"]?(makeVideoStatusFrame(recording: false, shootingMode: ShootingMode.slowMo.rawValue))
        #expect(pocket3Session.supportedZoomStops.isEmpty)
        let slowMoZoom = await pocket3Session.setZoom(factor: 2.0)
        #expect(!slowMoZoom)

        // Zoom-capable body (Pocket 4 Pro) succeeds while rolling, clamps requested zoom to model zoomMax,
        // and updates currentZoomFactor + confirms capability once fresh cam_lens_state readback arrives.
        #expect(!pocket4PSession.supportedZoomStops.isEmpty)
        let maxZoom = CameraModel.resolve(modelId: nil, name: "Osmo Pocket 4 Pro").zoomMax
        let pocket4PZoom = await pocket4PSession.setZoom(factor: 99.0)
        #expect(pocket4PZoom)
        #expect(pocket4PSession.requestedControlState.zoomFactor == maxZoom)
        #expect(!pocket4PSession.hasReportedZoomFactor)
        transport.onFrameByHost["192.168.8.102"]?(makeZoomLensPushFrame(factor: maxZoom))
        #expect(abs(pocket4PSession.currentZoomFactor - maxZoom) < 0.05)
        #expect(pocket4PSession.camera.capabilities[.switchLensOrZoom] == .confirmed)

        // Rejected zoom reply must not update currentZoomFactor.
        transport.replyStatusByCmdId[0xB8] = 0xE0
        let prevZoom = pocket4PSession.currentZoomFactor
        let rejectedZoom = await pocket4PSession.setZoom(factor: 1.0)
        #expect(!rejectedZoom)
        #expect(pocket4PSession.currentZoomFactor == prevZoom)

        pocket3Session.disconnect()
        pocket4PSession.disconnect()
        nanoSession.disconnect()
    }

    @Test("Connect All connects LAN-ready cameras concurrently first and runs BLE fallback serially")
    @MainActor
    func connectAllTwoPhaseLANThenSerialBLE() async throws {
        let transport = VideoTestTransport()
        let ble1 = UUID()
        let ble2 = UUID()
        let camLAN = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            bleIdentifier: ble1,
            lastKnownHost: "192.168.8.101"
        )
        let camNeedsBLE = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            bleIdentifier: ble2,
            lastKnownHost: "192.168.8.102"
        )
        transport.reachableHosts = ["192.168.8.101"]
        transport.commissionedHostsByID = [ble2: "192.168.8.102"]

        let secrets = InMemorySecretStore()
        try secrets.writeSecret("showpass123", account: StageControllerStore.showPasswordAccount)
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camLAN, camNeedsBLE])),
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.disconnectedCount == 2)
        await store.connectAllOffline()

        #expect(!store.isConnectingAll)
        #expect(store.disconnectedCount == 0)
        #expect(store.sessions[camLAN.id]?.linkStatus == .connected(host: "192.168.8.101"))
        #expect(store.sessions[camNeedsBLE.id]?.linkStatus == .connected(host: "192.168.8.102"))
        // LAN-ready camera never triggered BLE commissioning; only the offline power-cycled body did.
        #expect(transport.commissionedOrder == [ble2])

        store.sessions[camLAN.id]?.disconnect()
        store.sessions[camNeedsBLE.id]?.disconnect()
    }

    @Test("Issue #103: applyPreset validates camcap_video_format before 0x02/0x18 and requires fresh readback before confirming")
    @MainActor
    func applyPresetValidatesCamCapVideoFormatAndRequiresReadback() async {
        let transport = VideoTestTransport()
        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.140"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.140", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.140"]?(makeVideoStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.140"]?(makeVideoFormatPushFrame(resolution: .p1080, frameRate: .fps24))
        transport.onFrameByHost["192.168.8.140"]?(makeImageEffectColorPushFrame(.normal, model: session.resolvedModel))

        let handle = transport.handlesByHost["192.168.8.140"]!
        handle.sentFrames.removeAll()

        // 0. Before `camcap_video_format` has been advertised at all, Pocket 4 Pro MUST refuse
        // preset 0x02/0x18 writes cleanly with ZERO wire traffic!
        let beforeCapPreset = CameraPreset(name: "4K24 HDR", resolution: .p4K, frameRate: .fps24, colorMode: .hdr)
        let beforeCapOutcome = await session.applyPresetOutcome(beforeCapPreset)
        if case .rejected(let reason) = beforeCapOutcome {
            #expect(reason.contains("camcap_video_format"))
        } else {
            Issue.record("Expected preset before camcap_video_format to be rejected, got \(beforeCapOutcome)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Advertise only 1080p24 and 4K24 (no 4K30).
        transport.onFrameByHost["192.168.8.140"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p1080, frameRate: .fps24),
            VideoFormat(resolution: .p4K, frameRate: .fps24),
        ]))

        // 1. Unadvertised 4K30 preset MUST be rejected with ZERO 0x02/0x18 or 0x02/0x42 traffic!
        let unsupportedPreset = CameraPreset(name: "4K30 HDR", resolution: .p4K, frameRate: .fps30, colorMode: .hdr)
        let rejected = await session.applyPreset(unsupportedPreset)
        #expect(!rejected)
        #expect(handle.sentFrames.isEmpty)
        #expect(session.lastError?.contains("does not support") == true)

        // 2. Advertised 4K24 preset sends 0x02/0x18 + 0x02/0x42, but ACK alone does NOT overwrite
        // camera-reported telemetry or set lastAppliedPresetName until fresh readback arrives!
        let validPreset = CameraPreset(name: "4K24 HDR", resolution: .p4K, frameRate: .fps24, colorMode: .hdr)
        let accepted = await session.applyPresetOutcome(validPreset)
        #expect(accepted == .acceptedAwaitingReadback)
        let sentCmdIDs = handle.sentFrames.map(\.frame.cmdId)
        #expect(sentCmdIDs == [0x18, 0x42])
        #expect(session.lastAppliedPresetName == nil)
        #expect(session.telemetry.videoResolutionLabel == "1080p")
        #expect(session.telemetry.colorModeLabel == "Normal")
        #expect(session.requestedControlState.presetName == "4K24 HDR")
        #expect(session.requestedControlState.videoFormat == VideoFormat(resolution: .p4K, frameRate: .fps24))
        #expect(session.requestedControlState.colorMode == .hdr)

        // 3. Format readback alone updates videoResolutionLabel without prematurely confirming color/preset.
        transport.onFrameByHost["192.168.8.140"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps24))
        #expect(session.telemetry.videoResolutionLabel == "4K")
        #expect(session.requestedControlState.videoFormat == nil)
        #expect(session.lastAppliedPresetName == nil)

        // 4. Matching color readback completes preset confirmation and clears requestedControlState.
        transport.onFrameByHost["192.168.8.140"]?(makeImageEffectColorPushFrame(.hdr, model: session.resolvedModel))
        #expect(session.telemetry.colorModeLabel == "HDR")
        #expect(session.lastAppliedPresetName == "4K24 HDR")
        #expect(session.requestedControlState.presetName == nil)
        #expect(session.requestedControlState.colorMode == nil)

        // 5. An early color push arriving during the 0x02/0x18 format wait MUST NOT prematurely confirm
        // the subsequent 0x02/0x42 color write when no post-0x42 color readback arrives!
        let earlyPushPreset = CameraPreset(name: "1080p24 Normal", resolution: .p1080, frameRate: .fps24, colorMode: .normal)
        handle.sentFrames.removeAll()
        var injectedEarlyColorPush = false
        let previousOnSend = handle.onSend
        handle.onSend = { seq, frame in
            previousOnSend?(seq, frame)
            if frame.cmdSet == 0x02 && frame.cmdId == 0x18 && !injectedEarlyColorPush {
                injectedEarlyColorPush = true
                Task { @MainActor in
                    transport.onFrameByHost["192.168.8.140"]?(makeVideoFormatPushFrame(resolution: .p1080, frameRate: .fps24))
                    // Stale pre-0x42 color push matching target color arrives BEFORE 0x02/0x42 is sent!
                    transport.onFrameByHost["192.168.8.140"]?(makeImageEffectColorPushFrame(.normal, model: session.resolvedModel))
                }
            }
        }
        let earlyOutcome = await session.applyPresetOutcome(earlyPushPreset)
        handle.onSend = previousOnSend
        #expect(earlyOutcome == .acceptedAwaitingReadback)
        #expect(session.lastAppliedPresetName != "1080p24 Normal")
        #expect(session.requestedControlState.colorMode == .normal)
        #expect(session.requestedControlState.presetName == "1080p24 Normal")

        // Post-0x42 color readback confirms cleanly.
        transport.onFrameByHost["192.168.8.140"]?(makeImageEffectColorPushFrame(.normal, model: session.resolvedModel))
        #expect(session.lastAppliedPresetName == "1080p24 Normal")
        #expect(session.requestedControlState.presetName == nil)

        session.disconnect()
    }

    @Test("Issue #103: Pocket 3 first-picture format poke requires advertised alternative, tracks unresolved restoration, blocks Start, and never restores mid-recording")
    @MainActor
    func pocket3FirstPicturePokeHardening() async {
        let transport = VideoTestTransport()
        transport.replyStatusByCmdId[0x02] = 0x00

        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.141",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                firstPicturePokeSettleDuration: .milliseconds(15)
            )
        )
        let session = store.sessions[cam.id]!
        await session.connect(explicitHost: "192.168.8.141", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.141"]?(makeVideoStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.141"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))

        let handle = transport.handlesByHost["192.168.8.141"]!
        handle.sentFrames.removeAll()

        // 1. Without advertised `camcap_video_format`, hardcoded fallback MUST be disabled (zero 0x02/0x18).
        await session.runPocket3FirstPicturePokeIfSafe(generation: session.currentGeneration)
        #expect(handle.sentFrames.isEmpty)
        #expect(!session.hasUnresolvedFormatPoke)

        // 2. Advertising ONLY the current format `[4K30]` (no verified alternative) also sends zero 0x02/0x18.
        transport.onFrameByHost["192.168.8.141"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
        ]))
        await session.runPocket3FirstPicturePokeIfSafe(generation: session.currentGeneration)
        #expect(handle.sentFrames.isEmpty)
        #expect(!session.hasUnresolvedFormatPoke)

        // 3. Advertising `[4K30, 1080p30]` permits kick -> restore, yet restoration stays UNRESOLVED
        // after 0x00 ACK until fresh `cam_video_param_v2(4K30)` arrives, blocking Start Recording & Start All!
        transport.onFrameByHost["192.168.8.141"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))
        await session.runPocket3FirstPicturePokeIfSafe(generation: session.currentGeneration)

        let formatWrites = handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }
        #expect(formatWrites.count == 2)
        #expect(formatWrites[0].frame.payload.prefix(2) == [VideoResolution.p1080.rawValue, VideoFrameRate.fps30.rawValue])
        #expect(formatWrites[1].frame.payload.prefix(2) == [VideoResolution.p4K.rawValue, VideoFrameRate.fps30.rawValue])

        #expect(session.hasUnresolvedFormatPoke)
        #expect(session.unresolvedFormatPoke?.restoreCommandAcknowledged == true)
        #expect(store.eligibleStartCount == 0)

        // Direct Start Recording MUST be blocked with ZERO 0x02/0x02 wire traffic while unresolved!
        handle.sentFrames.removeAll()
        let blockedStart = await session.startRecording()
        if case .notSent = blockedStart {} else {
            Issue.record("Expected startRecording to be blocked while format poke is unresolved, got \(blockedStart)")
        }
        #expect(handle.sentFrames.isEmpty)

        // Start All MUST exclude the unresolved camera cleanly!
        let groupBlocked = await GroupRecordCoordinator.startAll(sessions: [session])
        #expect(groupBlocked.targetCount == 0)
        #expect(groupBlocked.exclusions.count == 1)
        #expect(handle.sentFrames.isEmpty)

        // Wrong format telemetry (still 1080p30) and unknown FPS index (0xFF) MUST NOT clear unresolvedFormatPoke!
        transport.onFrameByHost["192.168.8.141"]?(makeVideoFormatPushFrame(resolution: .p1080, frameRate: .fps30))
        #expect(session.hasUnresolvedFormatPoke)
        transport.onFrameByHost["192.168.8.141"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: VideoFrameRate(rawValue: 0xFF)))
        #expect(session.hasUnresolvedFormatPoke)
        #expect(store.eligibleStartCount == 0)

        // Competing preset/FPS writes are blocked while format recovery is unresolved!
        let blockedPreset = await session.applyPresetOutcome(CameraPreset(name: "4K30", resolution: .p4K, frameRate: .fps30, colorMode: .normal))
        if case .rejected = blockedPreset {} else {
            Issue.record("Expected competing preset write to be blocked while format poke is unresolved")
        }

        // Reconnect MUST PRESERVE unresolvedFormatPoke until fresh cam_video_param_v2(4K30) confirms!
        session.disconnect()
        #expect(session.hasUnresolvedFormatPoke)
        await session.connect(explicitHost: "192.168.8.141", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.141"]?(makeVideoStatusFrame(recording: false))
        #expect(session.hasUnresolvedFormatPoke)
        #expect(store.eligibleStartCount == 0)
        let blockedAfterReconnect = await session.startRecording()
        if case .notSent = blockedAfterReconnect {} else {
            Issue.record("Expected Start to remain blocked after reconnect until format confirmation")
        }

        // Fresh `cam_video_param_v2(4K30)` confirms restoration, clears unresolvedFormatPoke, and unblocks Start!
        transport.onFrameByHost["192.168.8.141"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        #expect(!session.hasUnresolvedFormatPoke)
        #expect(store.eligibleStartCount == 1)
        session.disconnect()

        // 4. Mid-recording safety with deterministic settle barrier:
        //    - While poke is suspended in settle, physical REC starts -> Stop All & direct Stop are NEVER blocked!
        //    - Restore 0x02/0x18 is NEVER transmitted during active recording or expired recording status!
        //    - Repeated restore refusals bound retries cleanly at maxRestoreRetries.
        final class PokeSettleGate: @unchecked Sendable {
            private let lock = NSLock()
            private var entered = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var sleepWaiter: CheckedContinuation<Void, Never>?
            private var released = false

            func enterAndHoldUntilCancelled() async {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        let (waiter, shouldResumeNow): (CheckedContinuation<Void, Never>?, Bool) = lock.withLock {
                            entered = true
                            let w = enteredWaiter
                            enteredWaiter = nil
                            if released || Task.isCancelled {
                                return (w, true)
                            }
                            sleepWaiter = cont
                            return (w, false)
                        }
                        waiter?.resume()
                        if shouldResumeNow {
                            cont.resume()
                        }
                    }
                } onCancel: {
                    self.release()
                }
            }

            func waitUntilEntered() async {
                await withCheckedContinuation { cont in
                    let alreadyEntered: Bool = lock.withLock {
                        if entered { return true }
                        enteredWaiter = cont
                        return false
                    }
                    if alreadyEntered { cont.resume() }
                }
            }

            func release() {
                let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                    released = true
                    let c = sleepWaiter
                    sleepWaiter = nil
                    return c
                }
                cont?.resume()
            }
        }
        final class MutableTestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var ms: Int64 = 10_000
            func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(.milliseconds(ms)) } }
            func advance(ms delta: Int64) { lock.withLock { ms += delta } }
        }
        let transport2 = VideoTestTransport()
        transport2.replyStatusByCmdId[0x02] = 0x00
        let cam2 = KitCamera(
            nickname: "Pocket 3 Live",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.142",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let settleGate = PokeSettleGate()
        let testClock = MutableTestClock()
        let session2 = DJIStationSession(
            camera: cam2,
            transport: transport2,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                staleLinkTimeout: .seconds(10),
                firstPicturePokeSettleDuration: .seconds(5)
            ),
            now: { testClock.now() },
            sleep: { _ in
                await settleGate.enterAndHoldUntilCancelled()
            }
        )
        await session2.connect(explicitHost: "192.168.8.142", allowBLEFallback: false)
        transport2.onFrameByHost["192.168.8.142"]?(makeVideoStatusFrame(recording: false))
        transport2.onFrameByHost["192.168.8.142"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        transport2.onFrameByHost["192.168.8.142"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))
        let handle2 = transport2.handlesByHost["192.168.8.142"]!
        handle2.sentFrames.removeAll()

        let pokeTask = Task { @MainActor in
            await session2.runPocket3FirstPicturePokeIfSafe(generation: session2.currentGeneration)
        }
        await settleGate.waitUntilEntered()
        #expect(session2.isFormatPokeInFlight)
        #expect(!session2.isCommandInFlight)

        // Simulate physical REC button press while poke is STILL in settle:
        // Stop All MUST be ready immediately (never blocked by format poke!) and settle aborts cleanly!
        transport2.onFrameByHost["192.168.8.142"]?(makeVideoStatusFrame(recording: true))
        let stopPlanWhilePokeActive = GroupRecordCoordinator.prepareStopAll(sessions: [session2])
        #expect(stopPlanWhilePokeActive != nil)
        #expect(stopPlanWhilePokeActive?.targetCameraIDs == [cam2.id])
        await pokeTask.value

        // ONLY the initial kick 0x02/0x18 was sent — ZERO restore 0x02/0x18 during active recording!
        let formatWritesDuringRec = handle2.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }
        #expect(formatWritesDuringRec.count == 1)
        #expect(session2.hasUnresolvedFormatPoke)
        #expect(session2.unresolvedFormatPoke?.phase == .restoreFailed)

        // Retrying restoration while recording MUST send zero wire frames!
        await session2.retryPendingFormatPokeRestoreIfSafe()
        #expect(handle2.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }.count == 1)

        // Expired recording status (> staleLinkTimeout) MUST NOT attempt restoration and marks .unknown!
        transport2.onFrameByHost["192.168.8.142"]?(makeVideoStatusFrame(recording: false))
        testClock.advance(ms: 11_000)
        await session2.retryPendingFormatPokeRestoreIfSafe()
        #expect(session2.telemetry.recording == .unknown)
        #expect(handle2.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }.count == 1)

        // Fresh stopped telemetry + repeated restore refusals bound retries at maxRestoreRetries (3).
        transport2.onFrameByHost["192.168.8.142"]?(makeVideoStatusFrame(recording: false))
        transport2.replyStatusByCmdId[0x18] = 0xE0
        for _ in 0..<5 {
            await session2.retryPendingFormatPokeRestoreIfSafe()
        }
        let writesAfterBoundedRetries = handle2.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x18 }.count
        #expect(writesAfterBoundedRetries == 1 + DJIStationSession.UnresolvedFormatPokeState.maxRestoreRetries)
        #expect(session2.hasUnresolvedFormatPoke)

        // Fresh cam_video_param_v2(4K30) resolves unresolvedFormatPoke cleanly!
        transport2.onFrameByHost["192.168.8.142"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        #expect(!session2.hasUnresolvedFormatPoke)
        session2.disconnect()

        // 5. Dropped kick ACK (timeout) + async onRecordingWillStart race:
        //    - If kick 0x02/0x18 times out without ACK, unresolvedFormatPoke MUST still be tracked!
        //    - If startRecording() enters onRecordingWillStart BEFORE the poke starts and the poke runs
        //      while suspended in onRecordingWillStart, Start MUST re-check and refuse without sending 0x02/0x02!
        let transport3 = VideoTestTransport()
        transport3.replyStatusByCmdId[0x02] = 0x00
        transport3.replyStatusByCmdId[0x18] = nil // Drop 0x02/0x18 ACK so kick times out!
        let cam3 = KitCamera(
            nickname: "Pocket 3 Timeout",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.143",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let session3 = DJIStationSession(
            camera: cam3,
            transport: transport3,
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .zero,
                controlReplyTimeout: .milliseconds(20),
                firstPicturePokeSettleDuration: .milliseconds(5)
            )
        )
        await session3.connect(explicitHost: "192.168.8.143", allowBLEFallback: false)
        transport3.onFrameByHost["192.168.8.143"]?(makeVideoStatusFrame(recording: false))
        transport3.onFrameByHost["192.168.8.143"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        transport3.onFrameByHost["192.168.8.143"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))
        let handle3 = transport3.handlesByHost["192.168.8.143"]!
        handle3.sentFrames.removeAll()

        // Suspend startRecording inside onRecordingWillStart while the kick runs and times out.
        session3.onRecordingWillStart = {
            await session3.runPocket3FirstPicturePokeIfSafe(generation: session3.currentGeneration)
        }
        let racedStart = await session3.startRecording()
        if case .notSent = racedStart {} else {
            Issue.record("Expected startRecording to re-check unresolved format poke after onRecordingWillStart, got \(racedStart)")
        }
        #expect(session3.hasUnresolvedFormatPoke)
        let recordFramesSent = handle3.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 }
        #expect(recordFramesSent.isEmpty)
        session3.disconnect()
    }

    @Test("Issue #103 Pass 2 Codex regressions: disconnect before kick ACK, Stop during pre-roll write, mode change during settle, stuck restore retry, playback guard, and manual-IP host reassignment")
    @MainActor
    func codexPass2FormatAndStopSafetyRegressions() async {
        // 1. Disconnect AFTER kick UDP transmission but BEFORE ACK arrives:
        //    unresolvedFormatPoke MUST survive disconnect/reconnect and block Start until 4K30 readback!
        let transport = VideoTestTransport()
        transport.replyStatusByCmdId[0x18] = nil // Hold kick ACK so we disconnect mid-flight!
        let cam = KitCamera(
            nickname: "Pocket 3 Drop",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.151",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .seconds(2))
        )
        await session.connect(explicitHost: "192.168.8.151", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.151"]?(makeVideoStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.151"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        transport.onFrameByHost["192.168.8.151"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))
        let handle = transport.handlesByHost["192.168.8.151"]!
        let prevOnSend = handle.onSend
        handle.onSend = { seq, frame in
            prevOnSend?(seq, frame)
            if frame.cmdSet == 0x02 && frame.cmdId == 0x18 {
                // Simulate link drop right after UDP packet leaves the socket (before any ACK).
                Task { @MainActor in
                    session.disconnect()
                }
            }
        }
        await session.runPocket3FirstPicturePokeIfSafe(generation: session.currentGeneration)
        #expect(session.hasUnresolvedFormatPoke)
        #expect(session.unresolvedFormatPoke?.phase == .restoreFailed)

        // Reconnect on same host -> Start MUST still be blocked until fresh 4K30 readback!
        await session.connect(explicitHost: "192.168.8.151", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.151"]?(makeVideoStatusFrame(recording: false))
        #expect(session.hasUnresolvedFormatPoke)
        let blockedStart = await session.startRecording()
        if case .notSent = blockedStart {} else {
            Issue.record("Expected Start blocked after pre-ACK disconnect, got \(blockedStart)")
        }

        // PR #113 manual-IP host reassignment without stationIdentity MUST clear recovery state
        // so automatic restoration never sends 0x02/0x18 to a different camera at the new host!
        var reassigned = session.camera
        reassigned.lastKnownHost = "192.168.8.199"
        session.applyMetadataUpdate(reassigned)
        #expect(!session.hasUnresolvedFormatPoke)
        session.disconnect()

        // 2. Direct Stop Recording AND confirmed Stop All MUST execute immediately while a
        //    pre-roll preset write is awaiting a slow 2s reply!
        let transport2 = VideoTestTransport()
        transport2.replyStatusByCmdId[0x18] = nil // Slow/dropped preset ACK (2s timeout)
        transport2.replyStatusByCmdId[0x02] = 0x00
        let cam2 = KitCamera(
            nickname: "Pocket 4P StopPriority",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.152",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let session2 = DJIStationSession(
            camera: cam2,
            transport: transport2,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, controlReplyTimeout: .milliseconds(250))
        )
        await session2.connect(explicitHost: "192.168.8.152", allowBLEFallback: false)
        transport2.onFrameByHost["192.168.8.152"]?(makeVideoStatusFrame(recording: false))
        transport2.onFrameByHost["192.168.8.152"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps24),
        ]))
        let handle2 = transport2.handlesByHost["192.168.8.152"]!
        let prevOnSend2 = handle2.onSend
        handle2.onSend = { seq, frame in
            prevOnSend2?(seq, frame)
            if frame.cmdSet == 0x02 && frame.cmdId == 0x02, frame.payload.first == 0x00 {
                Task { @MainActor in
                    transport2.onFrameByHost["192.168.8.152"]?(makeVideoStatusFrame(recording: false))
                }
            }
        }
        let presetTask = Task { @MainActor in
            await session2.applyPresetOutcome(CameraPreset(name: "4K24", resolution: .p4K, frameRate: .fps24, colorMode: .normal))
        }
        // Wait until 0x02/0x18 is transmitted and held in flight.
        for _ in 0..<40 where handle2.sentFrames.filter({ $0.frame.cmdId == 0x18 }).isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(session2.isCommandInFlight)
        #expect(!session2.isStopBlockedByCommandInFlight)

        // Physical REC button starts recording during the pre-roll wait:
        // (a) Direct stopRecording() MUST succeed immediately!
        transport2.onFrameByHost["192.168.8.152"]?(makeVideoStatusFrame(recording: true))
        let directStopOutcome = await session2.stopRecording()
        #expect(directStopOutcome == .confirmed)
        #expect(session2.telemetry.recording == .stopped)

        // (b) Re-enter recording while pre-roll write is still awaiting reply -> Stop All MUST prepare AND confirm!
        transport2.onFrameByHost["192.168.8.152"]?(makeVideoStatusFrame(recording: true))
        let stopPlan = GroupRecordCoordinator.prepareStopAll(sessions: [session2])
        #expect(stopPlan != nil)
        if let stopPlan {
            let stopResult = await GroupRecordCoordinator.confirmStopAll(stopPlan, sessions: [session2])
            #expect(stopResult?.confirmedCameraIDs == [cam2.id])
        }
        #expect(session2.telemetry.recording == .stopped)
        _ = await presetTask.value

        // PR #108 playback guard: when camera reports inPlayback (bit 30 of flags @0..3),
        // preset & FPS writes send zero 0x02/0x18 frames.
        handle2.sentFrames.removeAll()
        var playbackPayload = [UInt8](repeating: 0, count: 58)
        playbackPayload[0] = 0x01
        playbackPayload[3] = 0x40 // bit 30 = inPlayback
        playbackPayload[57] = ShootingMode.video.rawValue
        transport2.onFrameByHost["192.168.8.152"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 88, flags: 0x00,
            cmdSet: 0x02, cmdId: 0x80, payload: playbackPayload
        ))
        #expect(session2.isInPlaybackMode)
        let playbackPreset = await session2.applyPresetOutcome(CameraPreset(name: "4K24", resolution: .p4K, frameRate: .fps24, colorMode: .normal))
        if case .rejected = playbackPreset {} else {
            Issue.record("Expected preset to be rejected in playback mode, got \(playbackPreset)")
        }
        #expect(handle2.sentFrames.filter { $0.frame.cmdId == 0x18 }.isEmpty)
        session2.disconnect()

        // 3. Shooting mode changes during settle -> initial restore deferred (zero restore 0x02/0x18);
        //    AND persistent temporary format after restore ACK transitions to `.restoreFailed` so retry runs!
        let transport3 = VideoTestTransport()
        transport3.replyStatusByCmdId[0x18] = 0x00
        let cam3 = KitCamera(
            nickname: "Pocket 3 ModeChange",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.153",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        final class ModeChangeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var heldOnce = false
            private var released = false
            private var enteredWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            func enterAndHold() async {
                let shouldHold: Bool = lock.withLock {
                    if heldOnce { return false }
                    heldOnce = true
                    return true
                }
                guard shouldHold else { return }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        let (w, resumeNow): (CheckedContinuation<Void, Never>?, Bool) = lock.withLock {
                            let existing = enteredWaiter
                            enteredWaiter = nil
                            if released || Task.isCancelled {
                                return (existing, true)
                            }
                            releaseWaiter = cont
                            return (existing, false)
                        }
                        w?.resume()
                        if resumeNow { cont.resume() }
                    }
                } onCancel: {
                    self.release()
                }
            }
            func waitUntilEntered() async {
                await withCheckedContinuation { cont in
                    let done: Bool = lock.withLock {
                        if heldOnce { return true }
                        enteredWaiter = cont
                        return false
                    }
                    if done { cont.resume() }
                }
            }
            func release() {
                let c: CheckedContinuation<Void, Never>? = lock.withLock {
                    released = true
                    let r = releaseWaiter
                    releaseWaiter = nil
                    return r
                }
                c?.resume()
            }
        }
        let modeGate = ModeChangeGate()
        let session3 = DJIStationSession(
            camera: cam3,
            transport: transport3,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, firstPicturePokeSettleDuration: .seconds(5)),
            sleep: { _ in await modeGate.enterAndHold() }
        )
        await session3.connect(explicitHost: "192.168.8.153", allowBLEFallback: false)
        transport3.onFrameByHost["192.168.8.153"]?(makeVideoStatusFrame(recording: false))
        transport3.onFrameByHost["192.168.8.153"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        transport3.onFrameByHost["192.168.8.153"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))
        let handle3 = transport3.handlesByHost["192.168.8.153"]!
        handle3.sentFrames.removeAll()

        let pokeModeTask = Task { @MainActor in
            await session3.runPocket3FirstPicturePokeIfSafe(generation: session3.currentGeneration)
        }
        await modeGate.waitUntilEntered()
        // Operator switches camera to SlowMo during settle -> initial restore MUST NOT transmit 4K30!
        transport3.onFrameByHost["192.168.8.153"]?(makeVideoStatusFrame(
            recording: false,
            shootingMode: ShootingMode.slowMo.rawValue
        ))
        modeGate.release()
        await pokeModeTask.value
        #expect(handle3.sentFrames.filter { $0.frame.cmdId == 0x18 }.count == 1)
        #expect(session3.unresolvedFormatPoke?.phase == .restoreFailed)

        // Return to Video mode (and camera re-publishes Video mode camcap_video_format after mode switch)
        // -> bounded retry sends restore 0x02/0x18 (ACKed -> restoringAwaitingTelemetry).
        transport3.onFrameByHost["192.168.8.153"]?(makeVideoStatusFrame(recording: false))
        transport3.onFrameByHost["192.168.8.153"]?(makeCamCapVideoFormatFrame(formats: [
            VideoFormat(resolution: .p4K, frameRate: .fps30),
            VideoFormat(resolution: .p1080, frameRate: .fps30),
        ]))
        await session3.retryPendingFormatPokeRestoreIfSafe()
        #expect(handle3.sentFrames.filter { $0.frame.cmdId == 0x18 }.count == 2)
        #expect(session3.unresolvedFormatPoke?.phase == .restoringAwaitingTelemetry)

        // Camera keeps reporting temporary 1080p30 after restore ACK -> MUST transition to .restoreFailed
        // so bounded retry can run rather than blocking Start forever in .restoringAwaitingTelemetry!
        transport3.onFrameByHost["192.168.8.153"]?(makeVideoFormatPushFrame(resolution: .p1080, frameRate: .fps30))
        #expect(session3.unresolvedFormatPoke?.phase == .restoreFailed)
        #expect(session3.unresolvedFormatPoke?.restoreRetryAttempts == 1)
        await session3.retryPendingFormatPokeRestoreIfSafe()
        #expect(handle3.sentFrames.filter { $0.frame.cmdId == 0x18 }.count == 3)

        // Matching 4K30 readback resolves recovery cleanly!
        transport3.onFrameByHost["192.168.8.153"]?(makeVideoFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        #expect(!session3.hasUnresolvedFormatPoke)
        session3.disconnect()
    }

    // MARK: - Issue #200: Action 6 AVC frame_num reference-loss detection & safe IDR recovery

    private struct TestH264BitWriter {
        private var bytes: [UInt8] = []
        private var currentByte: UInt8 = 0
        private var bitsUsed = 0

        mutating func writeBit(_ bit: UInt32) {
            currentByte = (currentByte << 1) | UInt8(bit & 1)
            bitsUsed += 1
            if bitsUsed == 8 {
                bytes.append(currentByte)
                currentByte = 0
                bitsUsed = 0
            }
        }

        mutating func writeBits(_ value: UInt32, count: Int) {
            for shift in stride(from: count - 1, through: 0, by: -1) {
                writeBit((value >> shift) & 1)
            }
        }

        mutating func writeUE(_ value: UInt32) {
            let codeNum = value + 1
            let leadingZeros = 31 - codeNum.leadingZeroBitCount
            for _ in 0..<leadingZeros { writeBit(0) }
            writeBits(codeNum, count: leadingZeros + 1)
        }

        mutating func finishRBSP() -> [UInt8] {
            writeBit(1) // rbsp_stop_one_bit
            while bitsUsed != 0 { writeBit(0) }
            // Insert H.264 emulation-prevention byte 0x03 after 0x00 0x00 before 0x00..0x03.
            var escaped: [UInt8] = []
            var zeroCount = 0
            for byte in bytes {
                if zeroCount >= 2 && byte <= 0x03 {
                    escaped.append(0x03)
                    zeroCount = 0
                }
                escaped.append(byte)
                zeroCount = (byte == 0x00) ? (zeroCount + 1) : 0
            }
            return escaped
        }
    }

    private func makeTestAVCSPS(
        profileIdc: UInt32 = 100,
        log2MaxFrameNumMinus4: UInt32 = 0, // maxFrameNum = 16
        gapsAllowed: Bool = false,
        frameMbsOnly: Bool = true
    ) -> [UInt8] {
        var w = TestH264BitWriter()
        w.writeBits(profileIdc, count: 8)
        w.writeBits(0x00, count: 8) // constraint flags
        w.writeBits(40, count: 8)   // level 4.0
        w.writeUE(0)                // seq_parameter_set_id
        if profileIdc == 100 {
            w.writeUE(1) // chroma_format_idc = 4:2:0
            w.writeUE(0) // bit_depth_luma_minus8
            w.writeUE(0) // bit_depth_chroma_minus8
            w.writeBit(0) // qpprime_y_zero_transform_bypass_flag
            w.writeBit(0) // seq_scaling_matrix_present_flag
        }
        w.writeUE(log2MaxFrameNumMinus4)
        w.writeUE(2) // pic_order_cnt_type = 2 (no extra POC fields)
        w.writeUE(1) // max_num_ref_frames
        w.writeBit(gapsAllowed ? 1 : 0)
        w.writeUE(79) // pic_width_in_mbs_minus1 (1280)
        w.writeUE(44) // pic_height_in_map_units_minus1 (720)
        w.writeBit(frameMbsOnly ? 1 : 0)
        if !frameMbsOnly {
            w.writeBit(0) // mb_adaptive_frame_field_flag
        }
        w.writeBit(1) // direct_8x8_inference_flag
        w.writeBit(0) // frame_cropping_flag
        w.writeBit(0) // vui_parameters_present_flag
        return [0x67] + w.finishRBSP()
    }

    private func makeTestAVCPPS() -> [UInt8] {
        var w = TestH264BitWriter()
        w.writeUE(0) // pic_parameter_set_id
        w.writeUE(0) // seq_parameter_set_id
        w.writeBit(0) // entropy_coding_mode_flag (CAVLC)
        w.writeBit(0) // bottom_field_pic_order_in_frame_present_flag
        w.writeUE(0) // num_slice_groups_minus1
        w.writeUE(0) // num_ref_idx_l0_default_active_minus1
        w.writeUE(0) // num_ref_idx_l1_default_active_minus1
        w.writeBit(0) // weighted_pred_flag
        w.writeBits(0, count: 2) // weighted_bipred_idc
        w.writeUE(0) // pic_init_qp_minus26 (se(0) == ue(0))
        w.writeUE(0) // pic_init_qs_minus26
        w.writeUE(0) // chroma_qp_index_offset
        w.writeBit(1) // deblocking_filter_control_present_flag
        w.writeBit(0) // constrained_intra_pred_flag
        w.writeBit(0) // redundant_pic_cnt_present_flag
        return [0x68] + w.finishRBSP()
    }

    private func makeTestAVCSlice(
        isIDR: Bool,
        nalRefIdc: UInt8 = 2,
        sliceType: UInt32 = 0, // 0=P, 1=B, 2=I
        frameNum: UInt32,
        frameNumBitWidth: Int = 4,
        fieldPicFlag: Bool? = nil
    ) -> [UInt8] {
        let headerByte: UInt8 = ((nalRefIdc & 0x03) << 5) | (isIDR ? 5 : 1)
        var w = TestH264BitWriter()
        w.writeUE(0) // first_mb_in_slice
        w.writeUE(isIDR ? 2 : sliceType)
        w.writeUE(0) // pic_parameter_set_id
        w.writeBits(frameNum, count: frameNumBitWidth)
        if let fieldPicFlag {
            w.writeBit(fieldPicFlag ? 1 : 0)
        }
        w.writeBits(0xAB, count: 8) // dummy slice payload
        return [headerByte] + w.finishRBSP()
    }

    @Test("Issue #200: H.264 SPS & slice frame_num parser catches whole-frame reference drops without false positives")
    func avcFrameNumReferenceGapDetection() {
        let sps = makeTestAVCSPS(profileIdc: 100, log2MaxFrameNumMinus4: 0, gapsAllowed: false)
        let pps = makeTestAVCPPS()
        let spsInfo = LiveVideoFrameParser.parseAVCSPS(sps)
        #expect(spsInfo?.frameNumBitWidth == 4)
        #expect(spsInfo?.maxFrameNum == 16)
        #expect(spsInfo?.gapsInFrameNumAllowed == false)
        #expect(spsInfo?.frameMbsOnly == true)

        var parser = LiveVideoFrameParser()
        let idr0 = makeTestAVCSlice(isIDR: true, nalRefIdc: 3, frameNum: 0)
        #expect(parser.parse(annexBNAL(sps) + annexBNAL(pps) + annexBNAL(idr0))?.isKeyframe == true)
        #expect(parser.lastAVCReferenceFrameNum == 0)

        // Contiguous reference frames 1..15 and wrap-around to 0 pass cleanly, including dropped
        // non-reference frames (nal_ref_idc == 0).
        for n in UInt32(1)...15 {
            if n == 3 {
                // Non-reference frame carries frame_num == prevRef + 1 and does not advance prevRef.
                let nonRef = makeTestAVCSlice(isIDR: false, nalRefIdc: 0, sliceType: 1, frameNum: n)
                #expect(parser.parse(annexBNAL(nonRef))?.isKeyframe == false)
                #expect(parser.lastAVCReferenceFrameNum == 2)
            }
            let pFrame = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: n)
            #expect(parser.parse(annexBNAL(pFrame))?.isKeyframe == false)
            #expect(parser.lastAVCReferenceFrameNum == n)
        }
        // Wrap-around 15 -> 0 is contiguous (not a gap).
        let wrap0 = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 0)
        #expect(parser.parse(annexBNAL(wrap0))?.isKeyframe == false)
        #expect(parser.lastAVCReferenceFrameNum == 0)

        // Dropping whole reference P-frame #1: P-frame #2 arrives with frame_num=2 (expected=1).
        // Parser MUST reject P-frame #2 and subsequent P-frames until a fresh IDR arrives.
        let p2AfterDrop = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 2)
        #expect(parser.parse(annexBNAL(p2AfterDrop)) == nil)
        #expect(parser.awaitingKeyframe == true)
        #expect(parser.lastReferenceLossReason == "AVC frame_num gap expected=1 actual=2")

        let p3StillBroken = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 3)
        #expect(parser.parse(annexBNAL(p3StillBroken)) == nil)
        #expect(parser.awaitingKeyframe == true)

        // Fresh IDR(0) snaps right back and clears reference-loss state.
        let recoveryIDR = makeTestAVCSlice(isIDR: true, nalRefIdc: 3, frameNum: 0)
        #expect(parser.parse(annexBNAL(recoveryIDR))?.isKeyframe == true)
        #expect(parser.awaitingKeyframe == false)
        #expect(parser.lastReferenceLossReason == nil)
        #expect(parser.lastAVCReferenceFrameNum == 0)

        // When SPS sets gaps_in_frame_num_value_allowed_flag == 1, frame_num jumps are legal.
        var gapsAllowedParser = LiveVideoFrameParser()
        let gapsSPS = makeTestAVCSPS(profileIdc: 66, log2MaxFrameNumMinus4: 0, gapsAllowed: true)
        #expect(LiveVideoFrameParser.parseAVCSPS(gapsSPS)?.gapsInFrameNumAllowed == true)
        #expect(gapsAllowedParser.parse(annexBNAL(gapsSPS) + annexBNAL(pps) + annexBNAL(idr0))?.isKeyframe == true)
        #expect(gapsAllowedParser.parse(annexBNAL(p2AfterDrop))?.isKeyframe == false)
        #expect(gapsAllowedParser.awaitingKeyframe == false)
    }

    @Test("Issue #200: Idle Action 6 reference loss triggers rate-limited 09/A8 IDR refresh; recording never sends commands and refreshes cleanly after stop")
    @MainActor
    func action6ReferenceLossIdleRecoveryAndRecordingSafety() async throws {
        let clock = MutableVideoClock()
        let transport = VideoTestTransport()
        let action6 = KitCamera(
            nickname: "Osmo Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.108"
        )
        let session = DJIStationSession(
            camera: action6,
            transport: transport,
            onCameraUpdated: { _ in },
            timing: .init(
                retransmitDelay: .zero,
                keepaliveInterval: .milliseconds(5),
                staleLinkTimeout: .seconds(60)
            ),
            now: { clock.now }
        )
        await session.connect(explicitHost: "192.168.8.108", allowBLEFallback: false)
        let handle = try #require(transport.handlesByHost["192.168.8.108"])
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: false))

        session.setInlinePreviewEnabled(true)
        #expect(handle.startLiveViewCount == 1)
        #expect(session.canRefreshLivePreview)

        let sps = makeTestAVCSPS(profileIdc: 100, log2MaxFrameNumMinus4: 0, gapsAllowed: false)
        let pps = makeTestAVCPPS()
        let idr0 = makeTestAVCSlice(isIDR: true, nalRefIdc: 3, frameNum: 0)
        let p1 = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 1)
        let p2 = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 2)
        let p4Gap = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 4)

        // Seed valid initial AVC IDR + P1 directly through liveVideo controller.
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(sps) + annexBNAL(pps) + annexBNAL(idr0), at: clock.now))
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(p1), at: clock.now))
        #expect(session.liveVideo.awaitingReferenceRecoverySince == nil)

        // Advance past the 8 s initial enable cooldown with active streaming (P2 arrives cleanly at t=9.5 s),
        // then inject a whole-frame drop (P3 lost -> P4 arrives with frame_num=4).
        clock.advance(by: .milliseconds(9500))
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: false))
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(p2), at: clock.now))
        clock.advance(by: .milliseconds(500))
        #expect(!session.liveVideo.ingestAccessUnit(annexBNAL(p4Gap), at: clock.now))
        #expect(session.liveVideo.awaitingReferenceRecoverySince == clock.now)

        // Before 1.5 s natural-IDR grace window: NO premature 09/A8 sent (and NOT stalled).
        clock.advance(by: .milliseconds(500))
        try await Task.sleep(for: .milliseconds(25))
        #expect(handle.startLiveViewCount == 1)
        #expect(handle.recoverStalledCount == 0)

        // Past 1.5 s while confirmed stopped: session automatically sends idle 09/A8 IDR refresh!
        clock.advance(by: .seconds(2))
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: false))
        try await Task.sleep(for: .milliseconds(40))
        #expect(handle.startLiveViewCount == 2)

        // Camera answers with fresh IDR(0) -> recovery clears cleanly.
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(idr0), at: clock.now))
        #expect(session.liveVideo.awaitingReferenceRecoverySince == nil)

        // Manual Refresh Preview while streaming + confirmed stopped sends a safe refresh.
        clock.advance(by: .seconds(10))
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: false))
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(p1), at: clock.now))
        #expect(session.refreshLivePreviewIfSafe())
        #expect(handle.recoverStalledCount == 1)
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(idr0), at: clock.now))

        // Now simulate recording active: reference loss MUST send ZERO wire commands!
        clock.advance(by: .seconds(10))
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: true))
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(p1), at: clock.now))
        #expect(!session.canRefreshLivePreview)
        #expect(!session.refreshLivePreviewIfSafe())
        let sendsWhileRecordingStart = handle.startLiveViewCount
        #expect(!session.liveVideo.ingestAccessUnit(annexBNAL(p4Gap), at: clock.now))
        #expect(session.liveVideo.awaitingReferenceRecoverySince != nil)

        // Advance 3 s while recording: ZERO 09/A8 commands sent!
        clock.advance(by: .seconds(3))
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: true))
        try await Task.sleep(for: .milliseconds(40))
        #expect(handle.startLiveViewCount == sendsWhileRecordingStart)

        // Verify recording-safe hold release lets live P-frames resume without tearing down stream.
        session.liveVideo.releaseReferenceLossHoldForLiveContinuation()
        #expect(session.liveVideo.awaitingReferenceRecoverySince == nil)
        #expect(session.liveVideo.ingestAccessUnit(annexBNAL(p4Gap), at: clock.now))

        // Trigger another gap while recording, then confirm stop: idle/post-stop refresh fires!
        let p6Gap = makeTestAVCSlice(isIDR: false, nalRefIdc: 2, frameNum: 6)
        #expect(!session.liveVideo.ingestAccessUnit(annexBNAL(p6Gap), at: clock.now))
        #expect(session.liveVideo.awaitingReferenceRecoverySince != nil)
        clock.advance(by: .seconds(10))
        transport.onFrameByHost["192.168.8.108"]?(makeVideoStatusFrame(recording: false))
        try await Task.sleep(for: .milliseconds(40))
        #expect(handle.startLiveViewCount == sendsWhileRecordingStart + 1)

        session.disconnect()
    }
}

private final class MutableVideoClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: MonotonicInstant = .now()
    var now: MonotonicInstant { lock.withLock { current } }
    func advance(by duration: Duration) {
        lock.withLock { current = current + duration }
    }
}
