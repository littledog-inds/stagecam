import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class LensTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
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
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class LensTestTransport: DJIStationTransport {
    var handlesByHost: [String: LensTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var replyStatusByCmdId: [UInt8: UInt8] = [0xB8: 0x00]
    var autoReply = true

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = LensTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, self.autoReply, frame.cmdSet == 0x02,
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
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

/// Minimal conforming driver used to verify safe protocol-extension defaults on `CameraSessionController`.
@MainActor
private final class MinimalMockSessionController: CameraSessionController {
    let cameraID: UUID
    let camera: KitCamera
    var linkStatus: CameraLinkStatus = .disconnected
    var telemetry = CameraTelemetry()
    var linkMetrics: CameraLinkMetrics = .offline
    var lastError: String?
    var isCommandInFlight = false

    init(camera: KitCamera) {
        self.cameraID = camera.id
        self.camera = camera
    }

    func connect(explicitHost: String?) async {}
    func disconnect() {}
    func startRecording() async -> CameraCommandOutcome { .notSent("mock") }
    func stopRecording() async -> CameraCommandOutcome { .notSent("mock") }
    func runCapabilityTest() async -> Bool { false }
}

private func makeLensStatusFrame(
    recording: Bool,
    shootingMode: UInt8 = ShootingMode.video.rawValue,
    inPlayback: Bool = false
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    if inPlayback {
        // Playback flag bit 0x4000_0000 sits in status flags u32-LE at bytes 0...3.
        payload[3] = 0x40
    }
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

private func makeLensVideoFormatFrame(resolution: VideoResolution, frameRate: VideoFrameRate = .fps30) -> Duml.Frame {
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

private func makeCamFovPushFrame(rawFov: UInt32) -> Duml.Frame {
    let bytes: [UInt8] = [
        UInt8(rawFov & 0xFF),
        UInt8((rawFov >> 8) & 0xFF),
        UInt8((rawFov >> 16) & 0xFF),
        UInt8((rawFov >> 24) & 0xFF),
    ]
    let payload = SubscribePush.pack(name: "cam_fov", value: bytes)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 3,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

private func makeImageEffectPushFrame(colorMode: ColorMode, model: CameraModel? = nil) -> Duml.Frame {
    var bytes = [UInt8](repeating: 0, count: 9)
    bytes[2] = colorMode.wireByte(for: model)
    let payload = SubscribePush.pack(name: "cam_image_effect", value: bytes)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 4,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

private func makeCamLensStatePushFrame(lensPosition: UInt16) -> Duml.Frame {
    var bytes = [UInt8](repeating: 0, count: 16)
    bytes[14] = UInt8(lensPosition & 0xFF)
    bytes[15] = UInt8((lensPosition >> 8) & 0xFF)
    let payload = SubscribePush.pack(name: "cam_lens_state", value: bytes)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 6,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: payload
    )
}

private func makeBatteryPushFrame(percent: Int) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 36)
    payload[20] = UInt8(percent)
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 5,
        flags: 0x40,
        cmdSet: 0x0D,
        cmdId: 0x02,
        payload: payload
    )
}

@Suite("Optical Lens Selector & Multi-Lens Capability Gating", .serialized)
struct OpticalLensSelectorTests {
    @Test("Derives multi-lens profile for Pocket 4 Pro and single-lens profiles for Pocket 3, Pocket 4, Nano, and Action 6")
    func derivesDJICapabilityProfilesWithoutModelHardcoding() {
        let pocket4Pro = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro"))
        #expect(pocket4Pro.isMultiLens)
        #expect(pocket4Pro.lenses.map(\.displayLabel) == ["1x", "3x"])
        #expect(pocket4Pro.lenses.map(\.zoomFactor) == [1.0, 3.0])
        #expect(pocket4Pro.lenses.map(\.isOpticalNative) == [true, true])
        #expect(pocket4Pro.legalZoomStops(in: OpticalCaptureContext(shootingMode: .video)) == [1.0, 3.0, 6.0, 12.0, 18.0])
        // Restricted modes keep both physical optical lenses while blocking digital 6x/12x/18x.
        #expect(pocket4Pro.legalZoomStops(in: OpticalCaptureContext(shootingMode: .slowMotion)) == [1.0, 3.0])
        #expect(pocket4Pro.legalOpticalLenses(in: OpticalCaptureContext(shootingMode: .slowMotion)).map(\.displayLabel) == ["1x", "3x"])
        #expect(pocket4Pro.legalZoomStops(in: OpticalCaptureContext(shootingMode: .timeLapse)) == [1.0, 3.0])
        #expect(pocket4Pro.legalZoomStops(in: OpticalCaptureContext(shootingMode: .lowLight)) == [1.0, 3.0])

        let pocket3 = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3"))
        #expect(!pocket3.isMultiLens)
        #expect(pocket3.lenses.count == 1)
        #expect(pocket3.legalZoomStops(in: OpticalCaptureContext(shootingMode: .video, resolution: .p1080)) == [1.0, 2.0, 4.0])
        #expect(pocket3.legalZoomStops(in: OpticalCaptureContext(shootingMode: .video, resolution: .p2_7K)) == [1.0, 2.0, 3.0])
        #expect(pocket3.legalZoomStops(in: OpticalCaptureContext(shootingMode: .video, resolution: .p4K)) == [1.0, 2.0])
        #expect(pocket3.legalZoomStops(in: OpticalCaptureContext(shootingMode: .slowMotion, resolution: .p2_7K)) == [1.0])

        let pocket4 = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0021, name: "Osmo Pocket 4"))
        #expect(!pocket4.isMultiLens)
        #expect(pocket4.lenses.count == 1)

        let nano = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano"))
        #expect(!nano.isMultiLens)
        #expect(nano.lenses.count <= 1)

        let action6 = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6"))
        #expect(!action6.isMultiLens)
        #expect(action6.lenses.count <= 1)
    }

    @Test("Brand-neutral iPhone and Android multi-lens profiles model optical vs crop stops and mode/resolution restrictions")
    func brandNeutralSmartphoneProfilesAndRestrictionGating() {
        let iphonePro = OpticalLensProfile.iPhoneTripleLens(
            telephotoFactor: 5.0,
            telephotoFocalLengthMm: 120,
            includeSensorCrop2x: true,
            modeRestrictions: [
                .slowMotion: OpticalLensRestriction(
                    allowedLensIDs: ["wide-1x"],
                    reason: "Slow-Mo 240 fps locks to the 1x Wide sensor."
                ),
            ]
        )
        #expect(iphonePro.isMultiLens)
        #expect(iphonePro.lenses.map(\.displayLabel) == ["0.5x", "1x", "2x", "5x"])
        #expect(iphonePro.lenses.map(\.focalLengthEquivalentMm) == [13, 24, 48, 120])
        #expect(iphonePro.lenses.map(\.isOpticalNative) == [true, true, false, true])

        // Native 2x telephoto omits the duplicate 2x sensor-crop stop.
        let iphoneNative2x = OpticalLensProfile.iPhoneTripleLens(
            telephotoFactor: 2.0,
            telephotoFocalLengthMm: 52,
            includeSensorCrop2x: true
        )
        #expect(iphoneNative2x.lenses.map(\.displayLabel) == ["0.5x", "1x", "2x"])
        #expect(iphoneNative2x.lenses.map(\.isOpticalNative) == [true, true, true])

        let slowMoContext = OpticalCaptureContext(shootingMode: .slowMotion, resolution: .p1080)
        let slowMoOptions = iphonePro.options(in: slowMoContext)
        #expect(slowMoOptions.filter(\.isAvailable).map(\.lens.displayLabel) == ["1x"])
        #expect(iphonePro.legalZoomStops(in: slowMoContext) == [1.0])
        let teleOption = slowMoOptions.first { $0.lens.displayLabel == "5x" }
        #expect(teleOption?.isAvailable == false)
        #expect(teleOption?.unavailableReason == "Slow-Mo 240 fps locks to the 1x Wide sensor.")

        let androidQuad = OpticalLensProfile.androidMultiLens(
            modeRestrictions: [
                .slowMotion: OpticalLensRestriction(
                    allowedLensIDs: ["wide-1x"],
                    reason: "Restricted in Slow-Mo mode."
                ),
            ],
            resolutionRestrictions: [
                .p8K: OpticalLensRestriction(
                    allowedLensIDs: ["wide-1x", "tele-5x"],
                    reason: "8K recording supports 1x and 5x lenses only."
                ),
            ]
        )
        #expect(androidQuad.isMultiLens)
        #expect(androidQuad.lenses.map(\.displayLabel) == ["0.6x", "1x", "3x", "5x"])
        let android8K = OpticalCaptureContext(shootingMode: .video, resolution: .p8K)
        #expect(androidQuad.legalOpticalLenses(in: android8K).map(\.displayLabel) == ["1x", "5x"])
        #expect(androidQuad.legalZoomStops(in: android8K) == [1.0, 5.0])
        #expect(androidQuad.activeLens(forZoomFactor: 0.6)?.displayLabel == "0.6x")
        #expect(androidQuad.activeLens(forZoomFactor: 2.4)?.displayLabel == "1x")
        #expect(androidQuad.activeLens(forZoomFactor: 3.0)?.displayLabel == "3x")
        #expect(androidQuad.activeLens(forZoomFactor: 10.0)?.displayLabel == "5x")
    }

    @Test("OpenCine capability profile honors resolution ceilings and restricted modes for optical stops")
    func openCineProfileResolutionCeilingAndModeGating() {
        let customCapture = CameraCaptureProfile(
            supportsZoom: true,
            zoom: CameraZoomProfile(
                stops: [1, 3, 6],
                restrictedModes: [.slowMo],
                restrictedStops: [1],
                resolutionCeilings: [.p4K: 2.0]
            )
        )
        let profile = OpticalLensProfile.from(
            djiCaptureProfile: customCapture,
            opticalNativeStops: [1.0, 3.0]
        )
        #expect(profile.isMultiLens)
        #expect(profile.lenses.map(\.displayLabel) == ["1x", "3x"])

        let video1080 = OpticalCaptureContext(shootingMode: .video, resolution: .p1080)
        #expect(profile.legalOpticalLenses(in: video1080).map(\.displayLabel) == ["1x", "3x"])

        let video4K = OpticalCaptureContext(shootingMode: .video, resolution: .p4K)
        #expect(profile.legalOpticalLenses(in: video4K).map(\.displayLabel) == ["1x"])
        let teleAt4K = profile.availability(of: profile.lenses[1], in: video4K)
        #expect(!teleAt4K.isAvailable)
        #expect(teleAt4K.unavailableReason?.contains("4K") == true)

        let slowMo1080 = OpticalCaptureContext(shootingMode: .slowMotion, resolution: .p1080)
        #expect(profile.legalOpticalLenses(in: slowMo1080).map(\.displayLabel) == ["1x"])
        let teleInSlowMo = profile.availability(of: profile.lenses[1], in: slowMo1080)
        #expect(!teleInSlowMo.isAvailable)
        #expect(teleInSlowMo.unavailableReason?.contains("Slow-Mo") == true)
    }

    @Test("CameraSessionController protocol extension supplies safe defaults for drivers without multi-lens support")
    @MainActor
    func protocolExtensionSafeDefaults() async {
        let camera = KitCamera(nickname: "Future Cam", family: .iPhoneCamera, modelName: "Generic Phone")
        let session: any CameraSessionController = MinimalMockSessionController(camera: camera)

        #expect(session.opticalLensProfile == .none)
        #expect(session.availableOpticalLenses.isEmpty)
        #expect(!session.hasMultipleOpticalLenses)
        #expect(session.opticalLensOptions.isEmpty)
        #expect(session.activeOpticalLens == nil)
        #expect(session.currentZoomFactor == 1.0)
        #expect(session.pendingOpticalLensID == nil)

        let switched = await session.selectOpticalLens(.wide1x)
        #expect(!switched)
    }

    @Test("Pocket 4 Pro selects 3x and 1x via ACK-verified 0x02/0xB8 while recording without disrupting recording")
    @MainActor
    func pocket4ProOpticalLensSwitchACKAndRecordingSafety() async {
        let transport = LensTestTransport()
        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.101"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(wireTimeout: .milliseconds(80), retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeLensStatusFrame(recording: true))

        // Before live zoom telemetry or an ACKed switch arrives, activeOpticalLens stays honestly unknown (`nil`).
        #expect(!session.hasReportedZoomFactor)
        #expect(session.activeOpticalLens == nil)

        // Seed prior 1x cam_fov telemetry so we verify ACK updates currentZoomFactor instead of keeping stale 1x.
        transport.onFrameByHost["192.168.8.101"]?(makeCamFovPushFrame(rawFov: CamFov.rawAt1x))

        #expect(session.hasReportedZoomFactor)
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect(session.hasMultipleOpticalLenses)
        #expect(session.availableOpticalLenses.map(\.displayLabel) == ["1x", "3x"])
        #expect(session.activeOpticalLens?.displayLabel == "1x")

        let tele3x = session.availableOpticalLenses[1]
        let switchedTo3x = await session.selectOpticalLens(tele3x)
        #expect(switchedTo3x)
        // 0x00 ACK alone records requested lens without overwriting camera-reported zoom/lens telemetry.
        #expect(session.requestedControlState.opticalLensID == tele3x.id)
        #expect(session.currentZoomFactor == 1.0)
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        #expect(session.pendingOpticalLensID == nil)
        #expect(session.telemetry.recording.isConfirmedRecording)

        // Fresh cam_fov telemetry confirms 3x, clears requested lens, and confirms capability.
        transport.onFrameByHost["192.168.8.101"]?(makeCamFovPushFrame(rawFov: CamFov.rawAt3x))
        #expect(session.requestedControlState.opticalLensID == nil)
        #expect(abs(session.currentZoomFactor - 3.0) < 0.05)
        #expect(session.activeOpticalLens?.displayLabel == "3x")
        #expect(session.camera.capabilities[.switchLensOrZoom] == .confirmed)

        // Unrelated status and battery frames after confirmation preserve reported 3x lens.
        transport.onFrameByHost["192.168.8.101"]?(makeLensStatusFrame(recording: true))
        transport.onFrameByHost["192.168.8.101"]?(makeBatteryPushFrame(percent: 82))
        #expect(abs(session.currentZoomFactor - 3.0) < 0.05)
        #expect(session.activeOpticalLens?.displayLabel == "3x")
        #expect(session.telemetry.batteryPercent == 82)

        let handle = transport.handlesByHost["192.168.8.101"]!
        let zoomFrames = handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }
        #expect(zoomFrames.count == 1)
        #expect(zoomFrames[0].frame.payload == Commands.setZoomLens(CamFov.lens3x).payload)

        // Requesting an optical lens not present on this body rejects cleanly with zero wire traffic.
        let fake5x = OpticalLens(id: "tele-5x", displayLabel: "5x", zoomFactor: 5.0)
        let rejectedUnknown = await session.selectOpticalLens(fake5x)
        #expect(!rejectedUnknown)
        #expect(session.lastError?.contains("5x") == true)
        #expect(handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.count == 1)

        // Camera ACK refusal (0xE0) does not mutate active lens or stop recording.
        transport.replyStatusByCmdId[0xB8] = 0xE0
        let wide1x = session.availableOpticalLenses[0]
        let refused = await session.selectOpticalLens(wide1x)
        #expect(!refused)
        #expect(abs(session.currentZoomFactor - 3.0) < 0.05)
        #expect(session.activeOpticalLens?.displayLabel == "3x")
        #expect(session.telemetry.recording.isConfirmedRecording)

        // Camera ACK timeout clears pending state without mutating active lens or stopping recording.
        transport.autoReply = false
        let timedOut = await session.selectOpticalLens(wide1x)
        #expect(!timedOut)
        #expect(session.pendingOpticalLensID == nil)
        #expect(abs(session.currentZoomFactor - 3.0) < 0.05)
        #expect(session.telemetry.recording.isConfirmedRecording)

        // Confirm zero recordStop frames were ever transmitted during lens switching or failures.
        let stopFrames = handle.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        }
        #expect(stopFrames.isEmpty)

        session.disconnect()
    }

    @Test("Session gates and gracefully rejects restricted optical lenses in active mode/resolution and on single-lens bodies")
    @MainActor
    func sessionModeResolutionGatingAndSingleLensRejection() async {
        let transport = LensTestTransport()

        // 1. Multi-lens session with mode & 4K ceiling restrictions.
        let gatedProfile = OpticalLensProfile.from(
            djiCaptureProfile: CameraCaptureProfile(
                supportsZoom: true,
                zoom: CameraZoomProfile(
                    stops: [1, 3, 6],
                    restrictedModes: [.slowMo],
                    restrictedStops: [1],
                    resolutionCeilings: [.p4K: 2.0]
                )
            ),
            opticalNativeStops: [1.0, 3.0]
        )
        let multiCam = KitCamera(
            nickname: "Dual-Lens Cam",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.105"
        )
        let multiSession = DJIStationSession(
            camera: multiCam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            opticalLensProfileOverride: gatedProfile
        )
        await multiSession.connect(explicitHost: "192.168.8.105", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.105"]?(makeLensStatusFrame(recording: true, shootingMode: ShootingMode.video.rawValue))
        transport.onFrameByHost["192.168.8.105"]?(makeLensVideoFormatFrame(resolution: .p4K))

        let tele3x = multiSession.availableOpticalLenses[1]
        #expect(multiSession.opticalLensOptions.first { $0.id == tele3x.id }?.isAvailable == false)

        let blockedAt4K = await multiSession.selectOpticalLens(tele3x)
        #expect(!blockedAt4K)
        #expect(multiSession.lastError?.contains("4K") == true)
        #expect(multiSession.telemetry.recording.isConfirmedRecording)
        let multiHandle = transport.handlesByHost["192.168.8.105"]!
        #expect(multiHandle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.isEmpty)

        // Drop resolution to 1080p -> 3x becomes available and switches cleanly while recording.
        transport.onFrameByHost["192.168.8.105"]?(makeLensVideoFormatFrame(resolution: .p1080))
        #expect(multiSession.opticalLensOptions.first { $0.id == tele3x.id }?.isAvailable == true)
        let allowedAt1080 = await multiSession.selectOpticalLens(tele3x)
        #expect(allowedAt1080)
        #expect(multiSession.requestedControlState.opticalLensID == tele3x.id)
        #expect(multiSession.activeOpticalLens == nil)
        transport.onFrameByHost["192.168.8.105"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens3x))
        #expect(multiSession.activeOpticalLens?.displayLabel == "3x")

        // Enter SlowMo -> 3x is gated again and rejected without wire traffic.
        transport.onFrameByHost["192.168.8.105"]?(makeLensStatusFrame(recording: false, shootingMode: ShootingMode.slowMo.rawValue))
        #expect(multiSession.opticalLensOptions.first { $0.id == tele3x.id }?.isAvailable == false)
        let sentBeforeSlowMo = multiHandle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.count
        let blockedInSlowMo = await multiSession.selectOpticalLens(tele3x)
        #expect(!blockedInSlowMo)
        #expect(multiSession.lastError?.contains("Slow-Mo") == true)
        #expect(multiHandle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.count == sentBeforeSlowMo)

        // Playback mode rejects lens switch without wire traffic.
        transport.onFrameByHost["192.168.8.105"]?(makeLensStatusFrame(recording: false, shootingMode: ShootingMode.video.rawValue, inPlayback: true))
        let blockedInPlayback = await multiSession.selectOpticalLens(tele3x)
        #expect(!blockedInPlayback)
        #expect(multiSession.lastError?.contains("playback") == true)
        #expect(multiHandle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.count == sentBeforeSlowMo)

        // 2. Single-lens bodies (Pocket 3, Osmo Nano, Action 6) hide lens pills and reject selectOpticalLens cleanly.
        for (name, id, host) in [
            ("Osmo Pocket 3", 0x0020, "192.168.8.111"),
            ("Osmo Nano", 0x0019, "192.168.8.112"),
            ("Osmo Action 6", 0x0018, "192.168.8.113"),
        ] {
            let singleCam = KitCamera(nickname: name, family: .djiStation, modelName: name, modelId: id, lastKnownHost: host)
            let singleSession = DJIStationSession(
                camera: singleCam,
                transport: transport,
                timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
            )
            await singleSession.connect(explicitHost: host, allowBLEFallback: false)
            #expect(!singleSession.hasMultipleOpticalLenses)
            #expect(singleSession.availableOpticalLenses.count <= 1)
            let switched = await singleSession.selectOpticalLens(.wide1x)
            #expect(!switched)
            let zoomWrites = transport.handlesByHost[host]?.sentFrames.filter {
                $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8
            } ?? []
            #expect(zoomWrites.isEmpty)
            singleSession.disconnect()
        }

        multiSession.disconnect()
    }

    @Test("In-flight optical lens switch rejects duplicate taps without blocking recording commands")
    @MainActor
    func inFlightLensSwitchDoesNotBlockRecording() async throws {
        let transport = LensTestTransport()
        transport.autoReply = false

        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.120"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(wireTimeout: .seconds(2), retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.120", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.120"]?(makeLensStatusFrame(recording: false))

        let tele3x = session.availableOpticalLenses[1]
        let handle = transport.handlesByHost["192.168.8.120"]!
        let initialCount = handle.sentFrames.count

        let firstSwitch = Task { @MainActor in
            await session.selectOpticalLens(tele3x)
        }
        for _ in 0..<100 where handle.sentFrames.count == initialCount {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Lens switch is pending, yet `isCommandInFlight` remains false so Start/Stop Recording is never blocked!
        #expect(session.pendingOpticalLensID == tele3x.id)
        #expect(session.isZoomCommandInFlight)
        #expect(!session.isCommandInFlight)

        // Concurrent second lens tap AND concurrent setZoom are both cleanly rejected without extra 0x02/0xB8 frames.
        let duplicate = await session.selectOpticalLens(session.availableOpticalLenses[0])
        #expect(!duplicate)
        let concurrentZoom = await session.setZoom(factor: 6.0)
        #expect(!concurrentZoom)
        #expect(handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.count == 1)

        // Acknowledge the pending lens switch so the task finishes cleanly.
        if let pending = handle.sentFrames.last {
            transport.onFrameByHost["192.168.8.120"]?(Duml.Frame(
                sender: Duml.rxCamera,
                receiver: Duml.senderApp,
                seq: pending.seq,
                flags: 0xC0,
                cmdSet: 0x02,
                cmdId: pending.frame.cmdId,
                payload: [0x00]
            ))
        }
        let firstResult = await firstSwitch.value
        #expect(firstResult)
        #expect(session.pendingOpticalLensID == nil)
        #expect(!session.isZoomCommandInFlight)
        #expect(session.requestedControlState.opticalLensID == tele3x.id)
        #expect(session.activeOpticalLens == nil)
        transport.onFrameByHost["192.168.8.120"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens3x))
        #expect(session.activeOpticalLens?.displayLabel == "3x")

        // Reverse direction: an in-flight setZoom also blocks concurrent selectOpticalLens.
        let countBeforeZoom = handle.sentFrames.count
        let zoomTask = Task { @MainActor in
            await session.setZoom(factor: 6.0)
        }
        for _ in 0..<100 where handle.sentFrames.count == countBeforeZoom {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.isZoomCommandInFlight)
        #expect(!session.isCommandInFlight)
        let blockedLensDuringZoom = await session.selectOpticalLens(session.availableOpticalLenses[0])
        #expect(!blockedLensDuringZoom)
        if let pendingZoom = handle.sentFrames.last {
            transport.onFrameByHost["192.168.8.120"]?(Duml.Frame(
                sender: Duml.rxCamera,
                receiver: Duml.senderApp,
                seq: pendingZoom.seq,
                flags: 0xC0,
                cmdSet: 0x02,
                cmdId: pendingZoom.frame.cmdId,
                payload: [0x00]
            ))
        }
        #expect(await zoomTask.value)
        #expect(!session.isZoomCommandInFlight)
        // ACK alone keeps camera-reported 3x until fresh cam_lens_state reports 6x.
        #expect(session.requestedControlState.zoomFactor == 6.0)
        #expect(abs(session.currentZoomFactor - 3.0) < 0.05)
        transport.onFrameByHost["192.168.8.120"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lensPosition(for: 6.0)))
        #expect(abs(session.currentZoomFactor - 6.0) < 0.05)
        #expect(session.requestedControlState.zoomFactor == nil)

        session.disconnect()
    }

    @Test("D-Log2 color profile disables telephoto option and rejects zoom/lens commands cleanly without disrupting recording")
    @MainActor
    func dLog2DisablesTelephotoAndZoomWithoutDisruptingRecording() async {
        let transport = LensTestTransport()
        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.125"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.125", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.125"]?(makeLensStatusFrame(recording: true))
        transport.onFrameByHost["192.168.8.125"]?(makeCamFovPushFrame(rawFov: CamFov.rawAt1x))
        transport.onFrameByHost["192.168.8.125"]?(makeImageEffectPushFrame(colorMode: .dLog2, model: session.resolvedModel))

        #expect(session.opticalCaptureContext.colorProfile == .dLog2)
        let wide1x = session.availableOpticalLenses[0]
        let tele3x = session.availableOpticalLenses[1]
        let wideOption = session.opticalLensOptions.first { $0.id == wide1x.id }
        let teleOption = session.opticalLensOptions.first { $0.id == tele3x.id }
        #expect(wideOption?.isAvailable == true)
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        #expect(teleOption?.isAvailable == false)
        #expect(teleOption?.unavailableReason?.contains("D-Log2") == true)
        #expect(session.opticalLensProfile.zoomWriteBlockReason(in: session.opticalCaptureContext)?.contains("D-Log2") == true)
        #expect(session.supportedZoomStops.isEmpty)

        // All zoom/lens SETs (including 1x, 3x, and setZoom) reject cleanly with zero 0x02/0xB8 traffic.
        #expect(!(await session.selectOpticalLens(wide1x)))
        #expect(session.lastError?.contains("D-Log2") == true)
        #expect(!(await session.selectOpticalLens(tele3x)))
        #expect(session.lastError?.contains("D-Log2") == true)
        #expect(!(await session.setZoom(factor: 3.0)))
        #expect(session.telemetry.recording.isConfirmedRecording)

        let handle = transport.handlesByHost["192.168.8.125"]!
        #expect(handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }.isEmpty)

        // Switching color profile to D-Log restores telephoto selection immediately.
        transport.onFrameByHost["192.168.8.125"]?(makeImageEffectPushFrame(colorMode: .dLog, model: session.resolvedModel))
        #expect(session.opticalCaptureContext.colorProfile == .dLog)
        #expect(session.opticalLensOptions.first { $0.id == tele3x.id }?.isAvailable == true)
        #expect(await session.selectOpticalLens(tele3x))
        #expect(session.requestedControlState.opticalLensID == tele3x.id)
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        transport.onFrameByHost["192.168.8.125"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens3x))
        #expect(session.activeOpticalLens?.displayLabel == "3x")

        session.disconnect()
    }

    @Test("Physical sensor handoff threshold, combined mode/resolution ceilings, and observable playback state")
    @MainActor
    func sensorThresholdCombinedCeilingsAndObservablePlayback() async {
        // Physical sensor handoff: Pocket 4 Pro lens position 645 (~2.97x) is still wide sensor; 3.0x engages tele.
        let p4p = OpticalLensProfile.from(djiModel: CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro"))
        let lens645Factor = CamFov.factor(lens: 645) ?? 2.97
        #expect(p4p.activeLens(forZoomFactor: lens645Factor)?.displayLabel == "1x")
        #expect(p4p.activeLens(forZoomFactor: CamFov.teleEngage)?.displayLabel == "3x")

        // Resolution ceiling (3x) must NEVER bypass an active mode ceiling (2x) or explicit resolution stop list.
        let combinedProfile = OpticalLensProfile(
            lenses: [.wide1x],
            zoomStops: [1, 2, 4],
            modeRestrictions: [
                .slowMotion: OpticalLensRestriction(maxZoomFactor: 2.0),
            ],
            resolutionRestrictions: [
                .p2_7K: OpticalLensRestriction(maxZoomFactor: 3.0),
                .p4K: OpticalLensRestriction(maxZoomFactor: 3.0, allowedZoomStops: [1.0, 2.0]),
            ]
        )
        #expect(combinedProfile.legalZoomStops(in: OpticalCaptureContext(shootingMode: .slowMotion, resolution: .p2_7K)) == [1.0, 2.0])
        #expect(combinedProfile.legalZoomStops(in: OpticalCaptureContext(shootingMode: .video, resolution: .p4K)) == [1.0, 2.0])
        #expect(combinedProfile.legalZoomStops(in: OpticalCaptureContext(shootingMode: .video, resolution: .p2_7K)) == [1.0, 2.0, 3.0])

        // Observable playback state tracks 0x02/0x80 transitions and resets cleanly on disconnect.
        let transport = LensTestTransport()
        let cam = KitCamera(nickname: "Pocket 4 Pro", family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022, lastKnownHost: "192.168.8.126")
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.126", allowBLEFallback: false)
        #expect(!session.isInPlaybackMode)
        transport.onFrameByHost["192.168.8.126"]?(makeLensStatusFrame(recording: false, inPlayback: true))
        #expect(session.isInPlaybackMode)
        transport.onFrameByHost["192.168.8.126"]?(makeLensStatusFrame(recording: false, inPlayback: false))
        #expect(!session.isInPlaybackMode)
        transport.onFrameByHost["192.168.8.126"]?(makeLensStatusFrame(recording: false, inPlayback: true))
        #expect(session.isInPlaybackMode)
        session.disconnect()
        #expect(!session.isInPlaybackMode)
    }

    @Test("Fresh zoom reports override repeated clamped values, preserve 650->651 sensor crossings, and retired disconnects preserve reconnect errors")
    @MainActor
    func freshZoomClampLensThresholdCrossingAndRetiredReconnectError() async throws {
        let transport = LensTestTransport()
        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.127"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(wireTimeout: .seconds(2), retransmitDelay: .zero, keepaliveInterval: .zero, reconnectDelays: [.seconds(30)])
        )
        await session.connect(explicitHost: "192.168.8.127", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.127"]?(makeLensStatusFrame(recording: false))

        // 1. Sensor threshold crossing across 0.02 tolerance: lens 650 (~2.995x) -> 651 (3.000x).
        transport.onFrameByHost["192.168.8.127"]?(makeCamLensStatePushFrame(lensPosition: 650))
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        transport.onFrameByHost["192.168.8.127"]?(makeCamLensStatePushFrame(lensPosition: 651))
        #expect(session.activeOpticalLens?.displayLabel == "3x")
        #expect(session.currentZoomFactor == 3.0)

        // 1b. After cached cam_lens_state at 1x, an ACKed switch to 3x does NOT overwrite reported 1x
        // until fresh cam_lens_state arrives, and an obsolete cam_fov frame does not override cached lens1x.
        transport.onFrameByHost["192.168.8.127"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens1x))
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        #expect(await session.selectOpticalLens(session.availableOpticalLenses[1]))
        #expect(session.requestedControlState.opticalLensID == "tele-3x")
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        transport.onFrameByHost["192.168.8.127"]?(makeCamFovPushFrame(rawFov: CamFov.rawAt3x))
        #expect(session.activeOpticalLens?.displayLabel == "1x")
        transport.onFrameByHost["192.168.8.127"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens3x))
        #expect(session.currentZoomFactor == 3.0)
        #expect(session.activeOpticalLens?.displayLabel == "3x")
        #expect(session.requestedControlState.opticalLensID == nil)

        // 2. Older firmware clamped at 12x: camera reports 12x, ACKs 18x (must NOT overwrite 12x!),
        // then re-reports 12x with same raw bytes confirming the clamp.
        transport.onFrameByHost["192.168.8.127"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens12x))
        #expect(session.currentZoomFactor == 12.0)
        #expect(await session.setZoom(factor: 18.0))
        #expect(session.requestedControlState.zoomFactor == 18.0)
        #expect(session.currentZoomFactor == 12.0)
        // Fresh cam_lens_state still reporting lens12x clears requested zoom and stays at 12.0.
        transport.onFrameByHost["192.168.8.127"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens12x))
        #expect(session.currentZoomFactor == 12.0)
        #expect(session.requestedControlState.zoomFactor == nil)

        // 2b. Contradictory fresh zoom telemetry arriving during ACK wait (requested 18x, camera reported 12x)
        // MUST preserve 12x truth, log `readbackMismatch` (never `confirmed`), and NOT promote capability!
        let transport2 = LensTestTransport()
        let unconfirmedCam = KitCamera(
            nickname: "Pocket 4P UnconfirmedZoom",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.128"
        )
        let session2 = DJIStationSession(
            camera: unconfirmedCam,
            transport: transport2,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session2.connect(explicitHost: "192.168.8.128", allowBLEFallback: false)
        transport2.onFrameByHost["192.168.8.128"]?(makeLensStatusFrame(recording: false))
        transport2.onFrameByHost["192.168.8.128"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens12x))
        let handle2 = transport2.handlesByHost["192.168.8.128"]!
        let prevOnSend2 = handle2.onSend
        handle2.onSend = { seq, frame in
            if frame.cmdSet == 0x02 && frame.cmdId == 0xB8 {
                // Inject fresh contradictory 12x telemetry BEFORE ACK completes!
                Task { @MainActor in
                    transport2.onFrameByHost["192.168.8.128"]?(makeCamLensStatePushFrame(lensPosition: CamFov.lens12x))
                }
            }
            prevOnSend2?(seq, frame)
        }
        #expect(await session2.setZoom(factor: 18.0))
        handle2.onSend = prevOnSend2
        #expect(session2.currentZoomFactor == 12.0)
        #expect(session2.camera.capabilities[.switchLensOrZoom] != .confirmed)
        let lastZoomLog = session2.commandLog.last { $0.command == "setZoom" }
        #expect(lastZoomLog?.stage == "readbackMismatch")
        session2.disconnect()

        // 3. Retired connection during in-flight lens switch must NOT clobber scheduleReconnect's error.
        transport.autoReply = false
        let handle = transport.handlesByHost["192.168.8.127"]!
        let countBefore = handle.sentFrames.count
        let wide1x = session.availableOpticalLenses[0]
        let pendingTask = Task { @MainActor in
            await session.selectOpticalLens(wide1x)
        }
        for _ in 0..<100 where handle.sentFrames.count == countBefore {
            try await Task.sleep(for: .milliseconds(5))
        }
        session.scheduleReconnect(reason: "Datalink unhealthy")
        let outcome = await pendingTask.value
        #expect(!outcome)
        #expect(session.lastError == "Datalink unhealthy")

        session.disconnect()
        #expect(!session.hasReportedZoomFactor)
        #expect(session.activeOpticalLens == nil)
    }
}
