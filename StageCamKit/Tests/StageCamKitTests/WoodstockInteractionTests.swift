import CoreGraphics
import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class WoodstockTestHandle: DJIDatalinkHandle {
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
private final class WoodstockTestTransport: DJIStationTransport {
    var handlesByHost: [String: WoodstockTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var zoomReplyStatus: UInt8 = 0x00

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = WoodstockTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, frame.cmdSet == 0x02, frame.cmdId == 0xB8 else { return }
            let status = self.zoomReplyStatus
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0xC0,
                    cmdSet: 0x02,
                    cmdId: 0xB8,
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

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date) { self.current = initial }

    func now() -> Date {
        lock.withLock { current }
    }

    func set(_ next: Date) {
        lock.withLock { current = next }
    }
}

private final class FailingSaveShowKitStore: ShowKitPersistence, @unchecked Sendable {
    struct SaveFailure: Error {}
    private let lock = NSLock()
    private var kit: ShowKit
    var shouldFailSave = false

    init(initial: ShowKit) { self.kit = initial }

    func load() throws -> ShowKit {
        lock.withLock { kit }
    }

    func save(_ kit: ShowKit) throws {
        try lock.withLock {
            if shouldFailSave { throw SaveFailure() }
            self.kit = kit
        }
    }
}

private func makeStatusFrame(recording: Bool, elapsedSec: Int = 0, shootingMode: UInt8 = 0x01) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    let el = UInt16(min(max(elapsedSec, 0), Int(UInt16.max)))
    payload[29] = UInt8(el & 0xFF)
    payload[30] = UInt8((el >> 8) & 0xFF)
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

private func makeFormatPushFrame(resolution: VideoResolution, frameRate: VideoFrameRate) -> Duml.Frame {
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

@Suite("Woodstock full-screen interactions")
struct WoodstockInteractionTests {

    @Test("Pane ordering reconciles saved order, drops stale IDs, deduplicates, and appends new cameras")
    func paneOrderingReconciliationAndSwap() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let d = UUID()
        let stale = UUID()

        // Empty saved order defaults to available kit order.
        #expect(WoodstockPaneOrdering.resolvedOrder(savedOrder: [], availableIDs: [a, b, c]) == [a, b, c])

        // Saved order drops stale IDs, deduplicates, and appends newly added cameras.
        let resolved = WoodstockPaneOrdering.resolvedOrder(
            savedOrder: [c, stale, c, a],
            availableIDs: [a, b, c, d]
        )
        #expect(resolved == [c, a, b, d])

        // Swapping any camera with hero moves it into index 0 (62% hero top-left box).
        let heroSwapped = WoodstockPaneOrdering.swapping(d, with: c, in: resolved, availableIDs: [a, b, c, d])
        #expect(heroSwapped == [d, a, b, c])

        // Promoting to hero swaps target with index 0.
        let promoted = WoodstockPaneOrdering.promotingToHero(b, in: heroSwapped, availableIDs: [a, b, c, d])
        #expect(promoted == [b, a, d, c])

        // Self-swap or unknown ID is a clean no-op.
        #expect(WoodstockPaneOrdering.swapping(a, with: a, in: promoted, availableIDs: [a, b, c, d]) == promoted)
        #expect(WoodstockPaneOrdering.swapping(a, with: stale, in: promoted, availableIDs: [a, b, c, d]) == promoted)

        // Hit-test locates target pane and excludes source pane.
        let frames: [UUID: CGRect] = [
            a: CGRect(x: 0, y: 0, width: 620, height: 400),
            b: CGRect(x: 622, y: 0, width: 378, height: 400),
            c: CGRect(x: 0, y: 402, width: 378, height: 400),
        ]
        #expect(WoodstockPaneOrdering.hitTestTargetPane(at: CGPoint(x: 100, y: 100), paneFrames: frames, excluding: b) == a)
        #expect(WoodstockPaneOrdering.hitTestTargetPane(at: CGPoint(x: 100, y: 100), paneFrames: frames, excluding: a) == nil)
        #expect(WoodstockPaneOrdering.hitTestTargetPane(at: CGPoint(x: 999, y: 999), paneFrames: frames, excluding: a) == nil)
    }

    @Test("ShowKit and ControllerPreferences decode legacy JSON cleanly and round-trip Woodstock persistence")
    func codableBackwardCompatibilityAndRoundTrip() throws {
        // Legacy show-kit.json without woodstockPaneOrder or woodstockCornerRecTimerEnabled decodes cleanly.
        let legacyJSON = #"{"showNetworkSSID":"SHOW","cameras":[],"preferences":{"lowBatteryWarningPercent":25,"lowBatteryCriticalPercent":15,"lowBatteryHapticEnabled":true,"keepScreenAwake":true,"woodstockAsymmetricLayout":true}}"#
        let decodedLegacy = try JSONDecoder().decode(ShowKit.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.woodstockPaneOrder.isEmpty)
        #expect(decodedLegacy.preferences.woodstockCornerRecTimerEnabled == false)

        // Explicit null for woodstockPaneOrder also decodes cleanly.
        let nullOrderJSON = #"{"showNetworkSSID":"SHOW","cameras":[],"woodstockPaneOrder":null}"#
        let decodedNull = try JSONDecoder().decode(ShowKit.self, from: Data(nullOrderJSON.utf8))
        #expect(decodedNull.woodstockPaneOrder.isEmpty)

        // Round-trip through JSONFileShowKitStore preserves pane order and corner REC timer toggle.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("woodstock-kit-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let cam1 = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro")
        let cam2 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3")
        let kit = ShowKit(
            showNetworkSSID: "SHOW",
            cameras: [cam1, cam2],
            preferences: ControllerPreferences(woodstockCornerRecTimerEnabled: true),
            woodstockPaneOrder: [cam2.id, cam1.id]
        )

        let fileStore = JSONFileShowKitStore(fileURL: tempURL)
        try fileStore.save(kit)
        let reloaded = try fileStore.load()
        #expect(reloaded.woodstockPaneOrder == [cam2.id, cam1.id])
        #expect(reloaded.preferences.woodstockCornerRecTimerEnabled == true)
    }

    @Test("StageControllerStore persists pane swaps, rolls back on save failure, and prunes removed cameras")
    @MainActor
    func storePaneSwapPersistenceAndRollback() async {
        let camA = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let camB = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.102")
        let camC = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.103")

        let persistence = FailingSaveShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camA, camB, camC]))
        let transport = WoodstockTestTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.woodstockOrderedSessions.map(\.cameraID) == [camA.id, camB.id, camC.id])

        // Swap camC into the hero (index 0) slot and verify persistence.
        let swapped = store.swapWoodstockPanes(camC.id, with: camA.id)
        #expect(swapped)
        #expect(store.woodstockOrderedSessions.map(\.cameraID) == [camC.id, camB.id, camA.id])
        #expect(try! persistence.load().woodstockPaneOrder == [camC.id, camB.id, camA.id])

        // Thermal policy follows the new hero (camC gets full framerate under .serious).
        store.setWoodstockPreviewActive(true)
        store.applyThermalLevel(.serious)
        #expect(store.sessions[camC.id]?.liveVideo.policy.keyframeOnly == false)
        #expect(store.sessions[camA.id]?.liveVideo.policy.keyframeOnly == true)

        // Failed persistence rolls back in-memory pane order cleanly.
        persistence.shouldFailSave = true
        let failedSwap = store.swapWoodstockPanes(camB.id, with: camC.id)
        #expect(!failedSwap)
        #expect(store.woodstockOrderedSessions.map(\.cameraID) == [camC.id, camB.id, camA.id])
        persistence.shouldFailSave = false

        // Removing camC prunes it from persisted woodstockPaneOrder.
        let removed = await store.removeCamera(camC.id)
        #expect(removed)
        #expect(store.kit.woodstockPaneOrder == [camB.id, camA.id])
        #expect(store.woodstockOrderedSessions.map(\.cameraID) == [camB.id, camA.id])
    }

    @Test("Solo toggle state machine expands, switches, returns to mosaic, and reconciles removed cameras")
    func soloToggleAndReconciliation() {
        let a = UUID()
        let b = UUID()
        let c = UUID()
        let missing = UUID()

        var state = WoodstockInteractionState()
        #expect(!state.isSoloActive)
        #expect(state.visibleCameraIDs(orderedIDs: [a, b, c]) == [a, b, c])

        // Double-tap pane B enters solo view.
        state.toggleSolo(for: b, availableIDs: [a, b, c])
        #expect(state.soloCameraID == b)
        #expect(state.visibleCameraIDs(orderedIDs: [a, b, c]) == [b])

        // Double-tap pane B again returns to multi-angle mosaic.
        state.toggleSolo(for: b, availableIDs: [a, b, c])
        #expect(state.soloCameraID == nil)
        #expect(state.visibleCameraIDs(orderedIDs: [a, b, c]) == [a, b, c])

        // Unknown camera is ignored.
        state.toggleSolo(for: missing, availableIDs: [a, b, c])
        #expect(state.soloCameraID == nil)

        // Switching solo clears zoom pill from a different camera.
        let openedZoomPill = state.openZoomPill(for: a, supportedStops: [1.0, 2.0])
        #expect(openedZoomPill)
        state.toggleSolo(for: c, availableIDs: [a, b, c])
        #expect(state.soloCameraID == c)
        #expect(state.zoomPillCameraID == nil)

        // Removing the soloed camera reconciles cleanly back to mosaic.
        state.reconcile(availableIDs: [a, b])
        #expect(state.soloCameraID == nil)
        #expect(state.visibleCameraIDs(orderedIDs: [a, b]) == [a, b])
    }

    @Test("Zoom gesture clamping returns nil for non-zoom cameras and clamps pinch factors to profile ceilings")
    func zoomGestureClampingMath() {
        // Non-zoom cameras (empty stops or single 1x stop) return nil/false.
        #expect(!WoodstockZoomGestureMath.isZoomSupported(supportedStops: []))
        #expect(!WoodstockZoomGestureMath.isZoomSupported(supportedStops: [1.0]))
        #expect(WoodstockZoomGestureMath.clampedFactor(2.0, supportedStops: []) == nil)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: 2.0, supportedStops: []) == nil)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: 2.0, supportedStops: [1.0]) == nil)

        var state = WoodstockInteractionState()
        let nanoID = UUID()
        let openedNanoPill = state.openZoomPill(for: nanoID, supportedStops: [])
        #expect(!openedNanoPill)
        #expect(state.zoomPillCameraID == nil)

        // Pocket 3 at 4K ([1.0, 2.0]): clamps upper/lower bounds and quantizes to 0.1x.
        let p3Stops = [1.0, 2.0]
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: 0.4, supportedStops: p3Stops) == 1.0)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: 1.46, supportedStops: p3Stops) == 1.5)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.5, magnification: 3.0, supportedStops: p3Stops) == 2.0)

        // Pocket 4 Pro ([1.0, 2.0, 3.0, 4.0]): smooth range and formatting.
        let p4Stops = [1.0, 2.0, 3.0, 4.0]
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 2.0, magnification: 1.75, supportedStops: p4Stops) == 3.5)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 2.0, magnification: 9.0, supportedStops: p4Stops) == 4.0)
        #expect(WoodstockZoomGestureMath.nearestStop(to: 2.7, in: p4Stops) == 3.0)
        #expect(WoodstockZoomGestureMath.formatZoom(1.0) == "1x")
        #expect(WoodstockZoomGestureMath.formatZoom(2.5) == "2.5x")

        // Invalid / non-finite / non-positive gesture inputs return nil safely.
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: .nan, supportedStops: p4Stops) == nil)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: .infinity, supportedStops: p4Stops) == nil)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: 1.0, magnification: 0.0, supportedStops: p4Stops) == nil)
        #expect(WoodstockZoomGestureMath.clampedPinchFactor(baseFactor: -1.0, magnification: 1.5, supportedStops: p4Stops) == nil)
    }

    @Test("StageControllerStore.setZoom enforces DJICaptureCapabilityProfile and never disrupts active recording")
    @MainActor
    func storeZoomClampingAndRecordingSafety() async {
        let transport = WoodstockTestTransport()
        let camPocket4P = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let camPocket3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.102")
        let camNano = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.103")

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camPocket4P, camPocket3, camNano])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let p4 = store.sessions[camPocket4P.id]!
        let p3 = store.sessions[camPocket3.id]!
        let nano = store.sessions[camNano.id]!
        await p4.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await p3.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        await nano.connect(explicitHost: "192.168.8.103", allowBLEFallback: false)

        // All cameras actively rolling.
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: true, elapsedSec: 45))
        transport.onFrameByHost["192.168.8.102"]?(makeStatusFrame(recording: true, elapsedSec: 45))
        transport.onFrameByHost["192.168.8.102"]?(makeFormatPushFrame(resolution: .p4K, frameRate: .fps30))
        transport.onFrameByHost["192.168.8.103"]?(makeStatusFrame(recording: true, elapsedSec: 45))

        // Non-zoom Osmo Nano is a strict no-op (zero 0x02/0xB8 packets sent) and stays recording.
        let nanoBeforeCount = transport.handlesByHost["192.168.8.103"]?.sentFrames.count ?? 0
        let nanoZoomOK = await store.setZoom(for: camNano.id, factor: 2.0)
        #expect(!nanoZoomOK)
        #expect((transport.handlesByHost["192.168.8.103"]?.sentFrames.count ?? 0) == nanoBeforeCount)
        #expect(nano.telemetry.recording.isConfirmedRecording)

        // Pocket 3 in 4K clamps requested 5.0x -> 2.0x without overwriting telemetry before readback,
        // then updates currentZoomFactor when cam_lens_state arrives, and remains recording.
        let p3ZoomOK = await store.setZoom(for: camPocket3.id, factor: 5.0)
        #expect(p3ZoomOK)
        #expect(p3.requestedControlState.zoomFactor == 2.0)
        #expect(!p3.hasReportedZoomFactor)
        #expect(p3.telemetry.recording.isConfirmedRecording)
        let p3LensPos = CamFov.lensPosition(for: 2.0)
        var p3LensBytes = [UInt8](repeating: 0, count: 16)
        p3LensBytes[14] = UInt8(p3LensPos & 0xFF)
        p3LensBytes[15] = UInt8(p3LensPos >> 8)
        transport.onFrameByHost["192.168.8.102"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 31, flags: 0x00,
            cmdSet: 0x00, cmdId: 0x99, payload: SubscribePush.pack(name: "cam_lens_state", value: p3LensBytes)
        ))
        #expect(abs(p3.currentZoomFactor - 2.0) < 0.05)
        #expect(p3.requestedControlState.zoomFactor == nil)

        // Pocket 4 Pro zooms cleanly while rolling and clamps values above its profile ceiling.
        let maxP4Zoom = p4.supportedZoomStops.max()!
        let p4ZoomOK = await store.setZoom(for: camPocket4P.id, factor: maxP4Zoom + 10.0)
        #expect(p4ZoomOK)
        #expect(p4.requestedControlState.zoomFactor == maxP4Zoom)
        #expect(!p4.hasReportedZoomFactor)
        #expect(p4.telemetry.recording.isConfirmedRecording)
        let p4LensPos = CamFov.lensPosition(for: maxP4Zoom)
        var p4LensBytes = [UInt8](repeating: 0, count: 16)
        p4LensBytes[14] = UInt8(p4LensPos & 0xFF)
        p4LensBytes[15] = UInt8(p4LensPos >> 8)
        transport.onFrameByHost["192.168.8.101"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 32, flags: 0x00,
            cmdSet: 0x00, cmdId: 0x99, payload: SubscribePush.pack(name: "cam_lens_state", value: p4LensBytes)
        ))
        #expect(abs(p4.currentZoomFactor - maxP4Zoom) < 0.05)
        #expect(p4.requestedControlState.zoomFactor == nil)

        // Soloing a camera promotes its preview policy to hero without touching recording.
        store.setWoodstockPreviewActive(true)
        store.applyThermalLevel(.serious)
        store.setWoodstockSoloCamera(camNano.id)
        #expect(nano.liveVideo.policy.keyframeOnly == false)
        #expect(p4.liveVideo.policy.keyframeOnly == true)
        #expect(nano.telemetry.recording.isConfirmedRecording)
        #expect(p4.telemetry.recording.isConfirmedRecording)

        p4.disconnect()
        p3.disconnect()
        nano.disconnect()
    }

    @Test("Corner REC runtime helper stays honest when idle or unknown and formats MM:SS and H:MM:SS")
    func cornerRecRuntimeFormatting() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // Never returns elapsed time when no camera is confirmed recording.
        #expect(WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [42],
            activeTakeStartUTC: base,
            now: base.addingTimeInterval(60),
            hasConfirmedRecording: false
        ) == nil)

        // When recording is confirmed with no take start and no telemetry elapsed, stays nil (honest).
        #expect(WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [],
            activeTakeStartUTC: nil,
            now: base,
            hasConfirmedRecording: true
        ) == nil)

        // Uses telemetry samples when cameras were started individually (activeTake nil).
        #expect(WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [120, 522, 518],
            activeTakeStartUTC: nil,
            now: base,
            hasConfirmedRecording: true
        ) == 522)

        // Uses verified unbroken activeTake elapsed time monotonically even during brief telemetry stalls.
        #expect(WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [60],
            activeTakeStartUTC: base,
            now: base.addingTimeInterval(68),
            hasConfirmedRecording: true
        ) == 68)

        // Formats MM:SS under 1 hour and H:MM:SS at 1 hour+.
        #expect(WoodstockRecTimerFormatting.formatElapsed(-5) == "00:00")
        #expect(WoodstockRecTimerFormatting.formatElapsed(0) == "00:00")
        #expect(WoodstockRecTimerFormatting.formatElapsed(522) == "08:42")
        #expect(WoodstockRecTimerFormatting.formatElapsed(3599) == "59:59")
        #expect(WoodstockRecTimerFormatting.formatElapsed(3600) == "1:00:00")
        #expect(WoodstockRecTimerFormatting.formatElapsed(8109) == "2:15:09")
    }

    @Test("Corner REC timer excludes stale activeTake timestamp after individual stop and restart")
    @MainActor
    func cornerRecTimerExcludesStaleTakeEpoch() async {
        let transport = WoodstockTestTransport()
        let verifiedCaps: [CameraCapability: CapabilitySupport] = [
            .discover: .confirmed,
            .pair: .confirmed,
            .joinShowNetwork: .confirmed,
            .startStopRecording: .confirmed,
            .recordingState: .confirmed,
        ]
        let cam = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: verifiedCaps
        )
        let takeStart = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(takeStart)
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now() },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = store.sessions[cam.id]!
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)

        // Camera starts recording (epoch 1) and an activeTake is opened via cue marker.
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: true, elapsedSec: 10))
        _ = store.addCueMarker(label: "Take 1")
        #expect(store.activeTake != nil)
        #expect(store.currentTakeStartUTCForActiveRecording == store.activeTake?.startedAtUTC)

        // Operator stops camera individually (activeTake remains unfinalized), waits 10 minutes,
        // and starts a fresh individual recording (epoch 2, elapsedSec = 5).
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: false, elapsedSec: 0))
        let laterTime = takeStart.addingTimeInterval(600)
        clock.set(laterTime)
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: true, elapsedSec: 5))

        // Stale activeTake timestamp must be excluded so the timer shows 5s, not 600s.
        #expect(store.currentTakeStartUTCForActiveRecording == nil)
        let elapsed = WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [5],
            activeTakeStartUTC: store.currentTakeStartUTCForActiveRecording,
            now: laterTime,
            hasConfirmedRecording: true
        )
        #expect(elapsed == 5)

        // Cue marker dropped during an individually started recording with unknown elapsed seconds
        // must NOT turn the REC timer into a fabricated 00:00 clock anchored at cue time.
        let storeNoElapsed = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now() },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let sNoElapsed = storeNoElapsed.sessions[cam.id]!
        await sNoElapsed.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: true, elapsedSec: 0))
        _ = storeNoElapsed.addCueMarker(label: "Cue Without Elapsed")
        #expect(storeNoElapsed.activeTake != nil)
        #expect(storeNoElapsed.currentTakeStartUTCForActiveRecording == nil)
        #expect(WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [],
            activeTakeStartUTC: storeNoElapsed.currentTakeStartUTCForActiveRecording,
            now: laterTime.addingTimeInterval(30),
            hasConfirmedRecording: true
        ) == nil)

        sNoElapsed.disconnect()
        session.disconnect()
    }

    @Test("Temporary telemetry loss preserves activeTake and corner REC timer continuity")
    @MainActor
    func temporaryTelemetryLossPreservesTakeAndRecTimer() async {
        let transport = WoodstockTestTransport()
        let verifiedCaps: [CameraCapability: CapabilitySupport] = [
            .discover: .confirmed,
            .pair: .confirmed,
            .joinShowNetwork: .confirmed,
            .startStopRecording: .confirmed,
            .recordingState: .confirmed,
        ]
        let cam1 = KitCamera(
            nickname: "Pocket 4P",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: verifiedCaps
        )
        let cam2 = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.102",
            capabilities: verifiedCaps
        )
        let takeStart = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = TestClock(takeStart)
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam1, cam2])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now() },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let s1 = store.sessions[cam1.id]!
        let s2 = store.sessions[cam2.id]!
        await s1.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await s2.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        // Cam 1 starts rolling; activeTake opened with cue marker.
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: true, elapsedSec: 15))
        transport.onFrameByHost["192.168.8.102"]?(makeStatusFrame(recording: false, elapsedSec: 0))
        _ = store.addCueMarker(label: "Song 1")
        let originalTakeID = store.activeTake?.id
        let originalStart = store.activeTake?.startedAtUTC
        #expect(originalTakeID != nil)
        #expect(store.currentTakeStartUTCForActiveRecording == originalStart)

        // Simulate a brief link drop on Cam 1 (recording transitions to .unknown, never .stopped)
        // followed by reconnect while still rolling -> recordingEpoch increments, confirmedStopCount does NOT.
        s1.disconnect()
        #expect(s1.telemetry.recording == .unknown)
        await s1.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        clock.set(takeStart.addingTimeInterval(45))
        transport.onFrameByHost["192.168.8.101"]?(makeStatusFrame(recording: true, elapsedSec: 60))

        // After a disconnect/reconnect gap, unverified take start is withheld so an offline restart
        // cannot leak idle time; live camera telemetry elapsed seconds (60s) drive the corner timer.
        #expect(store.currentTakeStartUTCForActiveRecording == nil)
        #expect(WoodstockRecTimerFormatting.resolvedElapsedSeconds(
            recordingElapsedSamples: [60],
            activeTakeStartUTC: store.currentTakeStartUTCForActiveRecording,
            now: clock.now(),
            hasConfirmedRecording: true
        ) == 60)

        // Starting Cam 2 via Start All still extends the SAME take sidecar without splitting cues.
        transport.handlesByHost["192.168.8.102"]?.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            Task { @MainActor in
                transport.onFrameByHost["192.168.8.102"]?(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                transport.onFrameByHost["192.168.8.102"]?(makeStatusFrame(recording: true, elapsedSec: 0))
            }
        }
        let startResult = await store.startAllEligible()
        #expect(startResult?.confirmedCameraIDs == [cam2.id])
        #expect(store.activeTake?.id == originalTakeID)
        #expect(store.activeTake?.markers.count == 1)
        #expect(store.activeTake?.cameras.contains(where: { $0.cameraID == cam2.id }) == true)
        // Late camera join after the original timer anchor became unverified must NOT restore the stale anchor.
        #expect(store.currentTakeStartUTCForActiveRecording == nil)

        s1.disconnect()
        s2.disconnect()
    }
}
