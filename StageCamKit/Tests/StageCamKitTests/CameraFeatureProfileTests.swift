import Foundation
import Insta360Protocol
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Minimal Test Transport for Live DJI Session Zoom Write Gating

@MainActor
private final class FeatureProfileTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xD000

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
private final class FeatureProfileTestTransport: DJIStationTransport {
    var handlesByHost: [String: FeatureProfileTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = FeatureProfileTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0xB8 else { return }
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0xC0,
                    cmdSet: 0x02,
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

private func makeFeatureStatusFrame(
    recording: Bool,
    shootingMode: UInt8 = ShootingMode.video.rawValue
) -> Duml.Frame {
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

private func makeFeatureVideoFormatFrame(
    resolution: VideoResolution,
    frameRate: VideoFrameRate = .fps30
) -> Duml.Frame {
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

private func makeFeatureColorFrame(colorMode: ColorMode, model: CameraModel) -> Duml.Frame {
    var bytes = [UInt8](repeating: 0, count: 9)
    bytes[2] = colorMode.wireByte(for: model)
    let payload = SubscribePush.pack(name: "cam_image_effect", value: bytes)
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

@Suite("Unified CameraFeatureProfile, Optical vs. Digital Zoom & Firmware Gating", .serialized)
struct CameraFeatureProfileTests {

    // MARK: - Layer 1: Camera Catalog Digital Zoom Stops & Backwards Compatibility

    @Test("Bundled camera-catalog.json and compiledFallback stay aligned on optical and digital zoom stops")
    func catalogDigitalZoomStopsAndBackwardCompatibility() throws {
        let bundled = try CameraCatalog.loadFromBundle()
        let fallback = CameraCatalog.compiledFallback

        for id in [
            "dji-osmo-pocket-4-pro",
            "dji-osmo-pocket-4",
            "dji-osmo-pocket-3",
            "dji-osmo-action-6",
            "dji-osmo-nano",
            "insta360-luna-ultra",
            "insta360-luna-pro",
        ] {
            let b = try #require(bundled.model(id: id), "Missing bundled \(id)")
            let f = try #require(fallback.model(id: id), "Missing fallback \(id)")
            #expect(b.capabilities == f.capabilities)
        }

        let p4p = try #require(bundled.model(id: "dji-osmo-pocket-4-pro"))
        #expect(p4p.capabilities.opticalStops == [1.0, 3.0])
        #expect(p4p.capabilities.digitalZoomStops == [6.0, 12.0, 18.0])

        let p4 = try #require(bundled.model(id: "dji-osmo-pocket-4"))
        #expect(p4.capabilities.opticalStops == [1.0])
        #expect(p4.capabilities.digitalZoomStops == [2.0, 4.0])

        let p3 = try #require(bundled.model(id: "dji-osmo-pocket-3"))
        #expect(p3.capabilities.opticalStops == [1.0])
        #expect(p3.capabilities.digitalZoomStops == [2.0, 4.0])

        let action6 = try #require(bundled.model(id: "dji-osmo-action-6"))
        #expect(action6.capabilities.opticalStops == [1.0])
        #expect(action6.capabilities.digitalZoomStops.isEmpty)

        let nano = try #require(bundled.model(id: "dji-osmo-nano"))
        #expect(nano.capabilities.opticalStops == [1.0])
        #expect(nano.capabilities.digitalZoomStops.isEmpty)

        let lunaUltra = try #require(bundled.model(id: "insta360-luna-ultra"))
        #expect(lunaUltra.capabilities.opticalStops == [1.0, 3.0])
        #expect(lunaUltra.capabilities.multiLens == true)

        // Legacy JSON omitting digitalZoomStops decodes cleanly with empty digitalZoomStops.
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "catalogDate": "2026-12-01",
          "models": [
            {
              "id": "legacy-cam",
              "vendor": "Legacy",
              "modelName": "Legacy Dual",
              "family": "djiStation",
              "controlTransport": "wifiStation",
              "supportStatus": "experimental",
              "capabilities": {
                "multiLens": true,
                "opticalStops": [1.0, 2.0],
                "gimbal": false,
                "livePreview": true,
                "hevc": false,
                "bleStationCommissioning": false
              }
            }
          ]
        }
        """
        let decoded = try CameraCatalog.decode(from: Data(legacyJSON.utf8))
        let legacyEntry = try #require(decoded.model(id: "legacy-cam"))
        #expect(legacyEntry.capabilities.opticalStops == [1.0, 2.0])
        #expect(legacyEntry.capabilities.digitalZoomStops.isEmpty)
    }

    // MARK: - DJI Osmo Pocket 4 Pro

    @Test("Pocket 4 Pro separates 1x/3x optical from 6x/12x/18x digital, enforces Slow-Mo/D-Log2 locks, and gates 18x by firmware")
    func pocket4ProFeatureProfile() {
        let model = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let camera = KitCamera(
            nickname: "Center P4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )

        // 1. Unknown firmware (typical DJI DUML): 1x/3x optical + 6x/12x/18x digital, optimistic 18x with advisory note.
        let unknownFWProfile = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video, resolution: .p4K, colorProfile: .normal),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101")
            )
        )
        #expect(unknownFWProfile.effectiveFirmware == nil)
        #expect(unknownFWProfile.firmwareSource == .unknown)
        #expect(unknownFWProfile.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x", "3x"])
        #expect(unknownFWProfile.lensAndZoom.digitalStops.map(\.displayLabel) == ["6x", "12x", "18x"])
        #expect(unknownFWProfile.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(unknownFWProfile.lensAndZoom.writeBlockReason == nil)
        let stop18Unknown = unknownFWProfile.lensAndZoom.stops.first { $0.displayLabel == "18x" }
        #expect(stop18Unknown?.isOpticalNative == false)
        #expect(stop18Unknown?.isAvailable == true)
        #expect(stop18Unknown?.advisoryNote?.contains("12x") == true)
        #expect(unknownFWProfile.lensAndZoom.firmwareClampNote?.contains("01.02.1149") == true)

        // Normalized feature groups for Pocket 4 Pro.
        #expect(unknownFWProfile.exposureAndOptics.manualExposure.isInteractive)
        #expect(!unknownFWProfile.exposureAndOptics.variableAperture.isPresentOnHardware)
        #expect(unknownFWProfile.exposureAndOptics.focusMode.isInteractive)
        #expect(unknownFWProfile.exposureAndOptics.tapToFocus.isInteractive)
        let hasDLog2Color = unknownFWProfile.exposureAndOptics.colorModes.contains(.dLog2)
        #expect(hasDLog2Color)
        #expect(unknownFWProfile.audio.meterScale == .segment15MappedDBFS)
        #expect(unknownFWProfile.audio.directionalAudio.isInteractive)
        #expect(unknownFWProfile.gimbalAndFraming.panTiltRecenter.isInteractive)
        #expect(unknownFWProfile.gimbalAndFraming.panRangeDegrees == -62.0...218.0)
        #expect(unknownFWProfile.gimbalAndFraming.builtInTracking.isInteractive)
        #expect(!unknownFWProfile.bodyAndStealth.tallyLED.isInteractive)
        #expect(unknownFWProfile.bodyAndStealth.tallyLED.badgeLabel == "Unverified")
        #expect(!unknownFWProfile.bodyAndStealth.voiceControlLock.isInteractive)
        #expect(unknownFWProfile.bodyAndStealth.timecodeRead.isInteractive)
        #expect(unknownFWProfile.bodyAndStealth.mediaOffload.isInteractive)
        #expect(unknownFWProfile.transportAndPreview.livePreview.isInteractive)

        // 2. Below-minimum firmware (01.02.1100 < 01.02.1149): 18x blocked with clear firmware reason.
        var olderCamera = camera
        olderCamera.firmwareWhenTested = "01.02.1100"
        let downlevelProfile = CameraFeatureProfile.resolve(
            camera: olderCamera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101")
            )
        )
        #expect(downlevelProfile.effectiveFirmware == "01.02.1100")
        #expect(downlevelProfile.firmwareSource == .recordedWhenTested)
        let stop18Blocked = downlevelProfile.lensAndZoom.stops.first { $0.displayLabel == "18x" }
        #expect(stop18Blocked?.isAvailable == false)
        #expect(stop18Blocked?.unavailableReason == "Requires firmware 01.02.1149 or newer (current: 01.02.1100).")
        let stop12StillOK = downlevelProfile.lensAndZoom.stops.first { $0.displayLabel == "12x" }
        #expect(stop12StillOK?.isAvailable == true)

        // 3. Live telemetry firmware overrides recorded firmwareWhenTested when newer (01.02.1149).
        let currentProfile = CameraFeatureProfile.resolve(
            camera: olderCamera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "01.02.1149",
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101")
            )
        )
        #expect(currentProfile.effectiveFirmware == "01.02.1149")
        #expect(currentProfile.firmwareSource == .liveTelemetry)
        let stop18Current = currentProfile.lensAndZoom.stops.first { $0.displayLabel == "18x" }
        #expect(stop18Current?.isAvailable == true)
        #expect(stop18Current?.advisoryNote == nil)

        // 4. Slow-Mo restricts to optical 1x/3x and disables digital 6x/12x/18x with reason.
        let slowMoProfile = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "01.02.1149",
                captureContext: OpticalCaptureContext(shootingMode: .slowMotion, resolution: .p4K),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101")
            )
        )
        #expect(slowMoProfile.lensAndZoom.opticalStops.filter(\.isAvailable).map(\.displayLabel) == ["1x", "3x"])
        let allDigitalBlockedInSlowMo = slowMoProfile.lensAndZoom.digitalStops.allSatisfy { !$0.isAvailable }
        #expect(allDigitalBlockedInSlowMo)
        let stop6Reason = slowMoProfile.lensAndZoom.digitalStops.first?.unavailableReason ?? ""
        #expect(stop6Reason.contains("Slow-Mo"))

        // 5. D-Log2 locks zoom to 1x and blocks all zoom writes with an explicit reason.
        let dLog2Profile = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "01.02.1149",
                captureContext: OpticalCaptureContext(shootingMode: .video, resolution: .p4K, colorProfile: .dLog2),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101")
            )
        )
        #expect(dLog2Profile.lensAndZoom.writeBlockReason?.contains("D-Log2") == true)
        let anyInteractiveInDLog2 = dLog2Profile.lensAndZoom.stops.contains { dLog2Profile.lensAndZoom.isStopInteractive($0) }
        #expect(!anyInteractiveInDLog2)
        let teleInDLog2 = dLog2Profile.lensAndZoom.stops.first { $0.displayLabel == "3x" }
        #expect(teleInDLog2?.isAvailable == false)
    }

    // MARK: - DJI Osmo Pocket 3 & Pocket 4 (Non-Pro)

    @Test("Pocket 3 exposes 1x optical + 2x/4x digital with 2.7K (3x), 4K (2x), and Slow-Mo/Low-Light (1x) ceilings")
    func pocket3FeatureProfileAndResolutionCeilings() {
        let model = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let camera = KitCamera(
            nickname: "Stage Left P3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020
        )

        // 1080p Video: 1x optical + 2x, 4x digital all available.
        let p1080 = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0020),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video, resolution: .p1080),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.102")
            )
        )
        #expect(p1080.lensAndZoom.hasSelectableStops)
        #expect(!p1080.lensAndZoom.hasMultipleOpticalLenses)
        #expect(p1080.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x"])
        #expect(p1080.lensAndZoom.digitalStops.map(\.displayLabel) == ["2x", "4x"])
        let all1080Avail = p1080.lensAndZoom.stops.allSatisfy(\.isAvailable)
        #expect(all1080Avail)

        // 2.7K Video: 1x optical + 2x, 3x digital available; 4x disabled with 2.7K 3x cap reason.
        let p27K = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0020),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video, resolution: .p2_7K),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.102")
            )
        )
        #expect(p27K.lensAndZoom.legalZoomFactors == [1.0, 2.0, 3.0])
        let p27KStop3 = p27K.lensAndZoom.stops.first { $0.displayLabel == "3x" }
        #expect(p27KStop3?.isOpticalNative == false)
        #expect(p27KStop3?.isAvailable == true)
        let p27KStop4 = p27K.lensAndZoom.stops.first { $0.displayLabel == "4x" }
        #expect(p27KStop4?.isAvailable == false)
        #expect(p27KStop4?.unavailableReason?.contains("3x") == true)

        // 4K Video: 1x optical + 2x digital available; 4x disabled with 4K 2x cap reason.
        let p4K = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0020),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video, resolution: .p4K),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.102")
            )
        )
        #expect(p4K.lensAndZoom.legalZoomFactors == [1.0, 2.0])
        let p4KStop4 = p4K.lensAndZoom.stops.first { $0.displayLabel == "4x" }
        #expect(p4KStop4?.isAvailable == false)
        #expect(p4KStop4?.unavailableReason?.contains("2x") == true)

        // Slow-Mo & Low-Light: locked to 1x optical only.
        for restrictedMode in [OpticalShootingMode.slowMotion, OpticalShootingMode.lowLight] {
            let restricted = CameraFeatureProfile.resolve(
                camera: camera,
                driver: .dji(model: model, modelId: 0x0020),
                probe: CameraFeatureRuntimeProbe(
                    captureContext: OpticalCaptureContext(shootingMode: restrictedMode, resolution: .p1080),
                    recordingState: .stopped,
                    linkStatus: .connected(host: "192.168.8.102")
                )
            )
            #expect(restricted.lensAndZoom.legalZoomFactors == [1.0])
            let digitalBlocked = restricted.lensAndZoom.digitalStops.allSatisfy { !$0.isAvailable }
            #expect(digitalBlocked)
        }
    }

    @Test("Pocket 4 (non-Pro) exposes 1x optical + 2x/4x digital with gimbal and Slow-Mo lock")
    func pocket4NonProFeatureProfile() {
        let model = CameraModel.resolve(modelId: 0x0021, name: "Osmo Pocket 4")
        let camera = KitCamera(
            nickname: "Pocket 4",
            family: .djiStation,
            modelName: "Osmo Pocket 4",
            modelId: 0x0021
        )
        let profile = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0021),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video, resolution: .p4K),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.105")
            )
        )
        #expect(profile.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x"])
        #expect(profile.lensAndZoom.digitalStops.map(\.displayLabel) == ["2x", "4x"])
        #expect(profile.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(profile.gimbalAndFraming.panTiltRecenter.isInteractive)
        let hasDLog2 = profile.exposureAndOptics.colorModes.contains(.dLog2)
        #expect(!hasDLog2)
    }

    // MARK: - Action 6 & Osmo Nano

    @Test("Action 6 and Osmo Nano omit zoom stops cleanly while exposing Action 6 aperture & Voice Control lock")
    func action6AndNanoFeatureProfiles() {
        let action6Model = CameraModel.resolve(modelId: 0x0018, name: "Osmo Action 6")
        let action6Camera = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018
        )
        let action6 = CameraFeatureProfile.resolve(
            camera: action6Camera,
            driver: .dji(model: action6Model, modelId: 0x0018)
        )
        #expect(!action6.lensAndZoom.hasSelectableStops)
        #expect(action6.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x"])
        #expect(action6.lensAndZoom.digitalStops.isEmpty)
        #expect(!action6.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(action6.exposureAndOptics.variableAperture.isInteractive)
        #expect(action6.bodyAndStealth.voiceControlLock.isInteractive)
        #expect(!action6.gimbalAndFraming.panTiltRecenter.isPresentOnHardware)
        #expect(action6.bodyAndStealth.timecodeRead.isInteractive)

        let nanoModel = CameraModel.resolve(modelId: 0x0019, name: "Osmo Nano")
        let nanoCamera = KitCamera(
            nickname: "Overhead Nano",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019
        )
        let nano = CameraFeatureProfile.resolve(
            camera: nanoCamera,
            driver: .dji(model: nanoModel, modelId: 0x0019)
        )
        #expect(!nano.lensAndZoom.hasSelectableStops)
        #expect(nano.lensAndZoom.digitalStops.isEmpty)
        #expect(!nano.exposureAndOptics.variableAperture.isPresentOnHardware)
        #expect(!nano.bodyAndStealth.voiceControlLock.isInteractive)
        #expect(!nano.bodyAndStealth.timecodeRead.isPresentOnHardware)
        #expect(!nano.gimbalAndFraming.panTiltRecenter.isPresentOnHardware)
    }

    // MARK: - Insta360 Luna Ultra, Luna Pro, X-Series, & Future Catalog Multi-Lens Bodies

    @Test("Insta360 Luna Ultra derives 1x/3x optical from catalog offline (honestly unverified) and enables writes when active driver qualifies")
    func insta360LunaAndFutureCatalogBodies() throws {
        let lunaUltraCamera = KitCamera(
            nickname: "Luna Ultra",
            family: .insta360Luna,
            modelName: "Insta360 Luna Ultra"
        )

        // 1. Offline / catalog-only: optical 1x & 3x present, write support honestly unverified.
        let offlineUltra = CameraFeatureProfile.resolve(camera: lunaUltraCamera)
        #expect(offlineUltra.sources == [.catalog])
        #expect(offlineUltra.lensAndZoom.hasMultipleOpticalLenses)
        #expect(offlineUltra.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x", "3x"])
        #expect(!offlineUltra.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(offlineUltra.lensAndZoom.zoomWriteSupport.badgeLabel == "Unverified")
        #expect(offlineUltra.gimbalAndFraming.panTiltRecenter.isPresentOnHardware)
        #expect(offlineUltra.gimbalAndFraming.builtInTracking.isPresentOnHardware)

        // 2. Active hardware-qualified Luna Ultra session: 1x/3x optical + 2x/6x/15x digital, writable.
        let liveUltra = CameraFeatureProfile.resolve(
            camera: lunaUltraCamera,
            driver: .insta360Luna(model: .ultra, transportSupportsZoomWrites: true),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.120")
            )
        )
        #expect(liveUltra.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x", "3x"])
        #expect(liveUltra.lensAndZoom.digitalStops.map(\.displayLabel) == ["2x", "6x", "15x"])
        #expect(liveUltra.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(liveUltra.lensAndZoom.writeBlockReason == nil)

        // 3. Untested Luna Pro: 1x optical + 2x/4x digital, write support stays honestly unverified.
        let lunaProCamera = KitCamera(
            nickname: "Luna Pro",
            family: .insta360Luna,
            modelName: "Insta360 Luna Pro"
        )
        let livePro = CameraFeatureProfile.resolve(
            camera: lunaProCamera,
            driver: .insta360Luna(model: .pro, transportSupportsZoomWrites: true),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.121")
            )
        )
        #expect(livePro.lensAndZoom.opticalStops.map(\.displayLabel) == ["1x"])
        #expect(livePro.lensAndZoom.digitalStops.map(\.displayLabel) == ["2x", "4x"])
        #expect(!livePro.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(livePro.lensAndZoom.zoomWriteSupport.badgeLabel == "Unverified")

        // 4. Any future multi-lens catalog entry derives stops automatically without model-name code.
        let futureEntry = CameraCatalogEntry(
            id: "future-multi-lens-gimbal",
            vendor: "Acme",
            modelName: "Cinema Gimbal Pro",
            family: .insta360Luna,
            controlTransport: .wifiStation,
            supportStatus: .experimental,
            capabilities: CameraCapabilityFlags(
                multiLens: true,
                opticalStops: [0.5, 1.0, 3.0],
                digitalZoomStops: [6.0, 10.0],
                gimbal: true,
                livePreview: true,
                hevc: true,
                bleStationCommissioning: true,
                timecodeRead: true,
                builtInTracking: true
            )
        )
        let futureProfile = CameraFeatureProfile.resolve(catalogEntry: futureEntry)
        #expect(futureProfile.lensAndZoom.opticalStops.map(\.displayLabel) == ["0.5x", "1x", "3x"])
        #expect(futureProfile.lensAndZoom.digitalStops.map(\.displayLabel) == ["6x", "10x"])
        #expect(!futureProfile.lensAndZoom.zoomWriteSupport.isInteractive)

        // When a future session opts into live zoom writes, it enables cleanly via Layer 3.
        let futureWritable = CameraFeatureProfile.resolve(
            catalogEntry: futureEntry,
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.130"),
                supportsLiveZoomWrites: true
            )
        )
        #expect(futureWritable.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(futureWritable.lensAndZoom.writeBlockReason == nil)
    }

    @Test("Insta360 X-series (CE80 BLE) exposes BLE-only transport, no zoom stops, no preview, and screen toggle")
    func insta360XSeriesFeatureProfile() {
        let x5Camera = KitCamera(
            nickname: "Balcony X5",
            family: .insta360GPSRemote,
            modelName: "Insta360 X5"
        )
        let x5 = CameraFeatureProfile.resolve(
            camera: x5Camera,
            driver: .insta360GPSRemote(model: .x5),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "BLE")
            )
        )
        #expect(!x5.lensAndZoom.hasSelectableStops)
        #expect(!x5.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(x5.transportAndPreview.isBLEOnly)
        #expect(!x5.transportAndPreview.livePreview.isPresentOnHardware)
        #expect(!x5.gimbalAndFraming.panTiltRecenter.isPresentOnHardware)
        #expect(x5.bodyAndStealth.screenSleep.isInteractive)
    }

    // MARK: - iPhone & Android Camera Nodes

    @Test("iPhone and Android Camera Nodes mark physical lenses optical-native, distinguish sensor-crop stops, and lock switching while recording")
    func phoneCameraNodeFeatureProfiles() {
        let iphoneCamera = KitCamera(
            nickname: "Stage Right iPhone",
            family: .iPhoneCamera,
            modelName: "iPhone 18 Pro Max"
        )
        let iphoneLenses = [
            PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.5x", zoomFactor: 0.5, focalLengthEquivalentMm: 13),
            PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0, focalLengthEquivalentMm: 24),
            PhoneLensDescriptor(lens: .superTelephoto, displayLabel: "5x", zoomFactor: 5.0, focalLengthEquivalentMm: 120),
        ]

        // Stopped: all physical lenses are optical-native and interactive.
        let iphoneStopped = CameraFeatureProfile.resolve(
            camera: iphoneCamera,
            driver: .phoneNode(
                platform: .ios,
                opticalLensProfileOverride: OpticalLensProfile.iPhoneTripleLens(
                    telephotoFactor: 5.0,
                    telephotoFocalLengthMm: 120,
                    includeSensorCrop2x: true
                )
            ),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "26.0",
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.150"),
                phoneLenses: iphoneLenses,
                phonePlatform: .ios
            )
        )
        #expect(iphoneStopped.lensAndZoom.opticalStops.map(\.displayLabel) == ["0.5x", "1x", "5x"])
        #expect(iphoneStopped.lensAndZoom.digitalStops.map(\.displayLabel) == ["2x"])
        #expect(iphoneStopped.lensAndZoom.requiresStoppedForZoomWrite)
        #expect(iphoneStopped.lensAndZoom.zoomWriteSupport.isInteractive)
        #expect(iphoneStopped.lensAndZoom.writeBlockReason == nil)

        // Recording: lens switching locked cleanly to protect active take.
        let iphoneRecording = CameraFeatureProfile.resolve(
            camera: iphoneCamera,
            driver: .phoneNode(platform: .ios),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .recording(elapsedSeconds: 42),
                linkStatus: .connected(host: "192.168.8.150"),
                phoneLenses: iphoneLenses,
                phonePlatform: .ios
            )
        )
        #expect(iphoneRecording.lensAndZoom.writeBlockReason == "Stop recording before switching lenses.")
        let anyInteractiveWhileRecording = iphoneRecording.lensAndZoom.stops.contains {
            iphoneRecording.lensAndZoom.isStopInteractive($0)
        }
        #expect(!anyInteractiveWhileRecording)

        // Android Camera2 quad-lens node: all physical lenses optical-native with focal lengths.
        let androidCamera = KitCamera(
            nickname: "Pixel / Galaxy Node",
            family: .iPhoneCamera,
            modelName: "Galaxy S26 Ultra"
        )
        let androidLenses = [
            PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.6x", zoomFactor: 0.6, physicalCameraID: "2", focalLengthEquivalentMm: 13),
            PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0, physicalCameraID: "0", focalLengthEquivalentMm: 23),
            PhoneLensDescriptor(lens: .telephoto, displayLabel: "3x", zoomFactor: 3.0, physicalCameraID: "5", focalLengthEquivalentMm: 67),
            PhoneLensDescriptor(lens: .superTelephoto, displayLabel: "5x", zoomFactor: 5.0, physicalCameraID: "6", focalLengthEquivalentMm: 111),
        ]
        let androidProfile = CameraFeatureProfile.resolve(
            camera: androidCamera,
            driver: .phoneNode(platform: .android),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.151"),
                phoneLenses: androidLenses,
                phonePlatform: .android
            )
        )
        #expect(androidProfile.lensAndZoom.opticalStops.map(\.displayLabel) == ["0.6x", "1x", "3x", "5x"])
        #expect(androidProfile.lensAndZoom.digitalStops.isEmpty)
        #expect(androidProfile.lensAndZoom.opticalStops.map(\.focalLengthEquivalentMm) == [13, 23, 67, 111])
        #expect(androidProfile.transportAndPreview.previewCodecs == ["JPEG"])
        // Phone nodes do not embed hardware timecode or jam recording timecode without live evidence.
        #expect(!androidProfile.bodyAndStealth.timecodeRead.isInteractive)
        #expect(!androidProfile.bodyAndStealth.timecodeJam.isInteractive)
    }

    // MARK: - Zoom BTA-1

    @Test("Zoom BTA-1 exposes BLE-direct audio recorder profile with honest provisional vs. wire-confirmed evidence")
    func zoomBTA1FeatureProfile() throws {
        let zoomCamera = KitCamera(
            nickname: "FOH H4essential",
            family: .zoomBTA1,
            modelName: "Zoom H4essential"
        )
        let provisional = CameraFeatureProfile.resolve(
            camera: zoomCamera,
            driver: .zoomBTA1(profile: .h4EssentialProvisional)
        )
        #expect(!provisional.lensAndZoom.hasSelectableStops)
        #expect(provisional.lensAndZoom.stops.isEmpty)
        #expect(provisional.transportAndPreview.isBLEOnly)
        #expect(provisional.transportAndPreview.controlTransport == .bleDirect)
        #expect(!provisional.transportAndPreview.livePreview.isPresentOnHardware)
        #expect(provisional.transportAndPreview.protocolEvidence?.contains("provisional") == true)
        #expect(provisional.audio.meterScale == .unreported)

        let verifiedProfile = try ZoomBTA1GATTProfile.hardwareVerified(
            model: .h4Essential,
            evidenceNote: "Bench capture verified",
            serviceUUID: "FFF0",
            commandWriteCharacteristicUUID: "FFF1",
            telemetryNotifyCharacteristicUUID: "FFF2",
            transportOpcodes: ZoomBTA1TransportOpcodes(
                startRecord: [0x01, 0x10],
                stopRecord: [0x01, 0x11]
            )
        )
        let verified = CameraFeatureProfile.resolve(
            camera: zoomCamera,
            driver: .zoomBTA1(profile: verifiedProfile)
        )
        #expect(verified.audio.meterScale == .dbfs)
        #expect(verified.transportAndPreview.protocolEvidence?.contains("wire-confirmed") == true)
    }

    // MARK: - Generic Firmware-Version-Gated Capability Rules

    @Test("FeatureFirmwareRequirement handles below-minimum, meets-minimum, unknown-optimistic, and requiresConfirmedFirmware strictly")
    func genericFirmwareGatingRules() {
        let optimistic = FeatureFirmwareRequirement(
            minimumFirmware: "02.04.00",
            requiresConfirmedFirmware: false,
            unknownFirmwareNote: "Requires v2.4.0+; older builds clamp."
        )
        #expect(optimistic.evaluate(effectiveFirmware: "02.03.99").isAllowed == false)
        #expect(optimistic.evaluate(effectiveFirmware: "02.03.99").blockReason == "Requires firmware 02.04.00 or newer (current: 02.03.99).")
        #expect(optimistic.evaluate(effectiveFirmware: "02.04.00") == .satisfied(currentFirmware: "02.04.00"))
        #expect(optimistic.evaluate(effectiveFirmware: "02.05.01") == .satisfied(currentFirmware: "02.05.01"))
        #expect(optimistic.evaluate(effectiveFirmware: nil).isAllowed == true)
        #expect(optimistic.evaluate(effectiveFirmware: nil).advisoryNote == "Requires v2.4.0+; older builds clamp.")

        let strict = FeatureFirmwareRequirement(
            minimumFirmware: "03.00.00",
            requiresConfirmedFirmware: true
        )
        #expect(strict.evaluate(effectiveFirmware: nil).isAllowed == false)
        #expect(strict.evaluate(effectiveFirmware: nil).blockReason?.contains("03.00.00") == true)
        #expect(strict.evaluate(effectiveFirmware: "02.99.99").isAllowed == false)
        #expect(strict.evaluate(effectiveFirmware: "03.00.00").isAllowed == true)
        // Non-comparable format (e.g. beta suffix or mismatched segments) is blocked strictly.
        #expect(strict.evaluate(effectiveFirmware: "03.00.00-beta").isAllowed == false)
        #expect(strict.evaluate(effectiveFirmware: "03.00.00.01").isAllowed == false)

        // Apply generic feature-level firmware gate to an arbitrary camera capability.
        let model = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let cam = KitCamera(
            nickname: "P3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            firmwareWhenTested: "01.05.00.00"
        )
        let gatedProfile = CameraFeatureProfile.resolve(
            camera: cam,
            driver: .dji(model: model, modelId: 0x0020),
            probe: CameraFeatureRuntimeProbe(
                extraFeatureFirmwareRequirements: [
                    "timecodeRead": FeatureFirmwareRequirement(
                        minimumFirmware: "01.06.00.00",
                        requiresConfirmedFirmware: true
                    ),
                ]
            )
        )
        #expect(!gatedProfile.bodyAndStealth.timecodeRead.isInteractive)
        #expect(gatedProfile.bodyAndStealth.timecodeRead.badgeLabel == "FW Required")
        #expect(gatedProfile.bodyAndStealth.timecodeRead.detailText == "Requires firmware 01.06.00.00 or newer (current: 01.05.00.00).")
    }

    // MARK: - Live DJIStationSession Integration & Write Safety Gating

    @Test("DJIStationSession.selectZoomStop honors firmware gate, D-Log2 write block, and Pocket 3 4K ceiling with zero invalid wire traffic")
    @MainActor
    func djiSessionSelectZoomStopWriteGating() async throws {
        // 1. Pocket 4 Pro on confirmed downlevel firmware (01.02.1100): blocks 18x, allows 12x, blocks all in D-Log2.
        let p4pTransport = FeatureProfileTestTransport()
        let p4pCamera = KitCamera(
            nickname: "Main P4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.101",
            firmwareWhenTested: "01.02.1100"
        )
        let p4pSession = DJIStationSession(
            camera: p4pCamera,
            transport: p4pTransport,
            timing: .init(wireTimeout: .milliseconds(250), reconnectDelays: []),
            logStore: nil
        )
        await p4pSession.connect(explicitHost: "192.168.8.101")
        let p4pHandle = try #require(p4pTransport.handlesByHost["192.168.8.101"])
        let p4pOnFrame = try #require(p4pTransport.onFrameByHost["192.168.8.101"])
        p4pOnFrame(makeFeatureStatusFrame(recording: false, shootingMode: ShootingMode.video.rawValue))

        let p4pStops = p4pSession.featureProfile.lensAndZoom.stops
        let stop18 = try #require(p4pStops.first { $0.displayLabel == "18x" })
        let stop12 = try #require(p4pStops.first { $0.displayLabel == "12x" })
        #expect(!stop18.isAvailable)
        #expect(stop12.isAvailable)

        let framesBeforeBlocked18 = p4pHandle.sentFrames.count
        let ok18 = await p4pSession.selectZoomStop(stop18)
        #expect(!ok18)
        #expect(p4pHandle.sentFrames.count == framesBeforeBlocked18)

        let ok12 = await p4pSession.selectZoomStop(stop12)
        #expect(ok12)
        let sentZoomFrames = p4pHandle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }
        #expect(sentZoomFrames.count == 1)

        // Switch to D-Log2: all zoom writes (even 1x) must be blocked with zero wire frames.
        p4pOnFrame(makeFeatureColorFrame(colorMode: .dLog2, model: p4pSession.resolvedModel))
        let stop1DLog2 = try #require(p4pSession.featureProfile.lensAndZoom.stops.first { $0.displayLabel == "1x" })
        let framesBeforeDLog2 = p4pHandle.sentFrames.count
        let okDLog2 = await p4pSession.selectZoomStop(stop1DLog2)
        #expect(!okDLog2)
        #expect(p4pHandle.sentFrames.count == framesBeforeDLog2)

        p4pSession.disconnect()

        // 2. Pocket 3 at 4K: 2x digital succeeds, 4x digital is refused with zero wire traffic.
        let p3Transport = FeatureProfileTestTransport()
        let p3Camera = KitCamera(
            nickname: "Side P3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            lastKnownHost: "192.168.8.102"
        )
        let p3Session = DJIStationSession(
            camera: p3Camera,
            transport: p3Transport,
            timing: .init(wireTimeout: .milliseconds(250), reconnectDelays: []),
            logStore: nil
        )
        await p3Session.connect(explicitHost: "192.168.8.102")
        let p3Handle = try #require(p3Transport.handlesByHost["192.168.8.102"])
        let p3OnFrame = try #require(p3Transport.onFrameByHost["192.168.8.102"])
        p3OnFrame(makeFeatureStatusFrame(recording: false, shootingMode: ShootingMode.video.rawValue))
        p3OnFrame(makeFeatureVideoFormatFrame(resolution: .p4K, frameRate: .fps30))

        let p3Stop2 = try #require(p3Session.featureProfile.lensAndZoom.stops.first { $0.displayLabel == "2x" })
        let p3Stop4 = try #require(p3Session.featureProfile.lensAndZoom.stops.first { $0.displayLabel == "4x" })
        #expect(p3Stop2.isAvailable)
        #expect(!p3Stop4.isAvailable)

        let p3FramesBefore4x = p3Handle.sentFrames.count
        let okP3Stop4 = await p3Session.selectZoomStop(p3Stop4)
        #expect(!okP3Stop4)
        #expect(p3Handle.sentFrames.count == p3FramesBefore4x)

        let okP3Stop2 = await p3Session.selectZoomStop(p3Stop2)
        #expect(okP3Stop2)
        let p3SentZoom = p3Handle.sentFrames.filter { $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0xB8 }
        #expect(p3SentZoom.count == 1)

        p3Session.disconnect()
    }

    @Test("Live firmware clamp feedback surfaces an explicit operator clamp note")
    func liveFirmwareClampNoteDetection() {
        let model = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let camera = KitCamera(
            nickname: "P4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022
        )
        let clamped = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101"),
                reportedZoomFactor: 12.0,
                lastAcceptedZoomRequest: AcceptedZoomRequest(
                    baselineFactor: 12.0,
                    requestedFactor: 18.0,
                    observedFeedbackAfterAck: true
                )
            )
        )
        #expect(clamped.lensAndZoom.firmwareClampNote == "Camera firmware clamped 18x to 12x.")
        #expect(!clamped.capabilitySections.isEmpty)
        #expect(clamped.capabilitySections.count == 6)

        // Ordinary intermediate 1x -> 3x move with delayed 1x report must NOT misreport a firmware clamp.
        let delayedIntermediate = CameraFeatureProfile.resolve(
            camera: camera,
            driver: .dji(model: model, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "01.02.1149",
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101"),
                reportedZoomFactor: 1.0,
                lastAcceptedZoomRequest: AcceptedZoomRequest(
                    baselineFactor: 1.0,
                    requestedFactor: 3.0,
                    observedFeedbackAfterAck: true
                )
            )
        )
        #expect(delayedIntermediate.lensAndZoom.firmwareClampNote == nil)
    }

    @Test("Codex regressions: Shot Recall firmware gate, Pocket 3 1x-only write block, Luna unverified safety & foreign stop rejection, offline unit firmware")
    @MainActor
    func codexRegressionGuards() async throws {
        // 1. Pocket 4 Pro on downlevel 01.02.1100: Shot Recall 18x preset is blocked with zero DUML frames.
        let p4pTransport = FeatureProfileTestTransport()
        let p4pCamera = KitCamera(
            nickname: "Main P4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            lastKnownHost: "192.168.8.101",
            firmwareWhenTested: "01.02.1100"
        )
        let p4pSession = DJIStationSession(
            camera: p4pCamera,
            transport: p4pTransport,
            timing: .init(wireTimeout: .milliseconds(250), reconnectDelays: []),
            logStore: nil
        )
        await p4pSession.connect(explicitHost: "192.168.8.101")
        let p4pHandle = try #require(p4pTransport.handlesByHost["192.168.8.101"])
        let p4pOnFrame = try #require(p4pTransport.onFrameByHost["192.168.8.101"])
        p4pOnFrame(makeFeatureStatusFrame(recording: false, shootingMode: ShootingMode.video.rawValue))

        let shot18 = ShotRecallPreset(name: "Max 18x", opticalLensID: "tele-3x", zoomFactor: 18.0)
        let framesBeforeRecall = p4pHandle.sentFrames.count
        let recallResult = await p4pSession.recallShotPreset(shot18)
        #expect(!recallResult.isSuccess)
        #expect(p4pHandle.sentFrames.count == framesBeforeRecall)
        p4pSession.disconnect()

        // 2. Pocket 3 Slow-Mo (only 1x legal): writeBlockReason is set so 1x pill is not a dead button.
        let p3Model = CameraModel.resolve(modelId: 0x0020, name: "Osmo Pocket 3")
        let p3Cam = KitCamera(nickname: "P3", family: .djiStation, modelName: "Osmo Pocket 3", modelId: 0x0020)
        let p3SlowMo = CameraFeatureProfile.resolve(
            camera: p3Cam,
            driver: .dji(model: p3Model, modelId: 0x0020),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .slowMotion, resolution: .p1080),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.102")
            )
        )
        #expect(p3SlowMo.lensAndZoom.writeBlockReason?.contains("Slow-Mo") == true)
        let anyP3SlowMoInteractive = p3SlowMo.lensAndZoom.stops.contains { p3SlowMo.lensAndZoom.isStopInteractive($0) }
        #expect(!anyP3SlowMoInteractive)

        // 3. Offline Luna Ultra capabilities summary must NOT falsely claim Live-Safe Supported.
        let offlineLuna = CameraFeatureProfile.resolve(
            camera: KitCamera(nickname: "Luna", family: .insta360Luna, modelName: "Insta360 Luna Ultra")
        )
        let lensSection = try #require(offlineLuna.capabilitySections.first { $0.id == "lens-zoom" })
        let safetyRow = try #require(lensSection.rows.first { $0.id == "zoom-recording-safety" })
        #expect(!safetyRow.state.isInteractive)
        #expect(safetyRow.state.badgeLabel == "Unverified")

        // 4. Offline Gear Inventory unit prefers unit.lastSeenFirmware over stale camera.firmwareWhenTested.
        let upgradedKitCam = KitCamera(
            nickname: "Upgraded P4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: 0x0022,
            firmwareWhenTested: "01.02.1100"
        )
        let store = StageControllerStore(
            transport: FeatureProfileTestTransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [upgradedKitCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: InMemoryGearInventoryStore()
        )
        let upgradedUnit = OwnedCameraUnit(
            id: upgradedKitCam.id,
            catalogModelID: "dji-osmo-pocket-4-pro",
            modelNameFallback: "Osmo Pocket 4 Pro",
            nickname: "Upgraded P4P",
            lastSeenFirmware: "01.02.1149",
            verifiedFirmware: "01.02.1100"
        )
        let unitProfile = store.featureProfile(for: upgradedUnit)
        #expect(unitProfile.effectiveFirmware == "01.02.1149")
        #expect(unitProfile.firmwareSource == .lastSeenInventory)
        let unitStop18 = try #require(unitProfile.lensAndZoom.stops.first { $0.displayLabel == "18x" })
        #expect(unitStop18.isAvailable)

        // 5. Physical lens boundary: Pocket 4 Pro lens pos 650 (~2.995x) stays on 1x wide sensor and never matches 3x tele.
        let p4pModel = CameraModel.resolve(modelId: 0x0022, name: "Osmo Pocket 4 Pro")
        let p4pProfile = CameraFeatureProfile.resolve(
            camera: p4pCamera,
            driver: .dji(model: p4pModel, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "01.02.1149",
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101"),
                reportedZoomFactor: 2.99539
            )
        )
        #expect(p4pProfile.lensAndZoom.matchingStop(forZoomFactor: 2.99539) == nil)
        #expect(p4pProfile.lensAndZoom.activeOpticalStop(forZoomFactor: 2.99539)?.displayLabel == "1x")
        #expect(p4pProfile.lensAndZoom.matchingStop(forZoomFactor: 3.0)?.displayLabel == "3x")

        // 6. Delayed 1x feedback after requesting 18x on supported firmware must NOT misreport a firmware clamp.
        let delayed18x = CameraFeatureProfile.resolve(
            camera: p4pCamera,
            driver: .dji(model: p4pModel, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                telemetryFirmware: "01.02.1149",
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101"),
                reportedZoomFactor: 1.0,
                lastAcceptedZoomRequest: AcceptedZoomRequest(
                    baselineFactor: 1.0,
                    requestedFactor: 18.0,
                    observedFeedbackAfterAck: true
                )
            )
        )
        #expect(delayed18x.lensAndZoom.firmwareClampNote == nil)

        // 7. Manual-IP Action 6 without explicit hardware modelId 0x0018 must NOT mark voiceControlLock supported.
        let action6Model = CameraModel.resolve(modelId: nil, name: "Osmo Action 6")
        let manualAction6 = KitCamera(
            nickname: "Manual Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: nil
        )
        let manualAction6Profile = CameraFeatureProfile.resolve(
            camera: manualAction6,
            driver: .dji(model: action6Model, modelId: nil)
        )
        #expect(!manualAction6Profile.bodyAndStealth.voiceControlLock.isInteractive)

        // 8. Unqualified CE80 model must report transportState unsupported (not supported).
        let unqualifiedCE80 = CameraFeatureProfile.resolve(
            camera: KitCamera(nickname: "Ace", family: .insta360GPSRemote, modelName: "Insta360 Ace Pro"),
            driver: .insta360GPSRemote(model: nil)
        )
        #expect(!unqualifiedCE80.transportAndPreview.transportState.isInteractive)
        #expect(unqualifiedCE80.transportAndPreview.transportState.badgeLabel == "Unsupported")

        // 9. Disconnected phone node keeps catalog-only lenses honestly unverified; Android fallback vendor is "Android".
        let disconnectedPhone = CameraFeatureProfile.resolve(
            camera: KitCamera(nickname: "Galaxy", family: .iPhoneCamera, modelName: "Galaxy S26 Ultra"),
            driver: .phoneNode(platform: .android),
            probe: CameraFeatureRuntimeProbe(linkStatus: .disconnected)
        )
        #expect(disconnectedPhone.vendor == "Android")
        #expect(!disconnectedPhone.lensAndZoom.zoomWriteSupport.isInteractive)

        // 10. Unlisted Gear Inventory unit never inherits fake DJI station Wi-Fi / SoftAP capabilities.
        let unlistedUnit = OwnedCameraUnit(
            catalogModelID: "custom-galaxy-s26-ultra",
            modelNameFallback: "Galaxy S26 Ultra",
            nickname: "Retired Android",
            lastSeenFirmware: "16.0"
        )
        let unlistedProfile = store.featureProfile(for: unlistedUnit)
        #expect(unlistedProfile.transportAndPreview.controlTransport == .manualOnly)
        #expect(!unlistedProfile.transportAndPreview.supportsStationWiFi)
        #expect(!unlistedProfile.transportAndPreview.supportsDirectSoftAP)
        #expect(unlistedProfile.firmwareSource == .lastSeenInventory)

        // 11. Out-of-range phone zoom factors never trap Int conversion in OpticalLens.formatZoomLabel.
        let extremeLens = PhoneLensDescriptor(
            lens: .telephoto,
            displayLabel: "Huge",
            zoomFactor: 1e30,
            focalLengthEquivalentMm: nil
        )
        let safePhoneProfile = CameraFeatureProfile.resolve(
            camera: KitCamera(nickname: "Phone", family: .iPhoneCamera, modelName: "iPhone 18 Pro Max"),
            driver: .phoneNode(platform: .ios),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.150"),
                phoneLenses: [extremeLens]
            )
        )
        #expect(OpticalLens.formatZoomLabel(1e30) == "1x")
        #expect(!safePhoneProfile.lensAndZoom.zoomWriteSupport.isInteractive)

        // 12. 1x -> 18x request on unknown firmware that settles at 12x reports a firmware clamp.
        let clampedFrom1x = CameraFeatureProfile.resolve(
            camera: KitCamera(nickname: "P4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", modelId: 0x0022),
            driver: .dji(model: p4pModel, modelId: 0x0022),
            probe: CameraFeatureRuntimeProbe(
                captureContext: OpticalCaptureContext(shootingMode: .video),
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.101"),
                reportedZoomFactor: 12.0,
                lastAcceptedZoomRequest: AcceptedZoomRequest(
                    baselineFactor: 1.0,
                    requestedFactor: 18.0,
                    observedFeedbackAfterAck: true
                )
            )
        )
        #expect(clampedFrom1x.lensAndZoom.firmwareClampNote == "Camera firmware clamped 18x to 12x.")

        // 13. Offline iPhone catalog profile keeps timecodeRead unverified and preview described as LAN JPEG.
        let iphoneCatalogEntry = try #require(CameraCatalog.bundled.model(id: "apple-iphone-camera-node"))
        let offlineIPhone = CameraFeatureProfile.resolve(catalogEntry: iphoneCatalogEntry)
        #expect(!offlineIPhone.bodyAndStealth.timecodeRead.isInteractive)
        #expect(offlineIPhone.transportAndPreview.livePreview.detailText?.contains("JPEG") == true)
    }
}
