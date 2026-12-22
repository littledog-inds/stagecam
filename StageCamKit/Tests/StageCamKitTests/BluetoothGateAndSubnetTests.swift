import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

@MainActor
private final class GateTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false

    init(host: String) { self.host = host }

    @discardableResult func send(_ frame: Duml.Frame) -> UInt16? { nil }
    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? { nil }
    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class GateTestTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var activeBLECount = 0
    var maxConcurrentBLE = 0
    var startedOrder: [UUID] = []
    var reachableHosts: Set<String> = []
    var hostsByBLE: [UUID: String] = [:]
    var failBLEIDs: Set<UUID> = []
    var bleStepDelay: Duration = .milliseconds(40)

    func localStationAddress() -> String? { localIP }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { reachableHosts.contains(host) }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard reachableHosts.contains(host) else {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        return GateTestHandle(host: host)
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}

    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> DJICommissionResult {
        activeBLECount += 1
        maxConcurrentBLE = max(maxConcurrentBLE, activeBLECount)
        startedOrder.append(camera.id)
        defer { activeBLECount -= 1 }

        try await Task.sleep(for: bleStepDelay)
        if failBLEIDs.contains(camera.id) {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        let host = hostsByBLE[camera.id]
        if let host {
            reachableHosts.insert(host)
        }
        return DJICommissionResult(verifiedHost: host, stationIdentity: Data("id-\(camera.name)".utf8))
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        activeBLECount += 1
        maxConcurrentBLE = max(maxConcurrentBLE, activeBLECount)
        defer { activeBLECount -= 1 }
        try? await Task.sleep(for: bleStepDelay)
        return true
    }
}

@Suite("Issue #47 Global BLE Serialization & Show Subnet Mismatch Audit", .serialized)
struct BluetoothGateAndSubnetTests {
    @Test("ShowSubnetAudit catches home-Wi-Fi fallback, clears on connect, and handles missing/invalid IPs")
    func subnetAuditCases() {
        let cameras = [
            SubnetCameraHost(lastKnownHost: "192.168.8.203", isConnected: false),
            SubnetCameraHost(lastKnownHost: "192.168.8.171", isConnected: false),
            SubnetCameraHost(lastKnownHost: "192.168.8.108", isConnected: false),
        ]

        // iPad hopped to home Wi-Fi (192.168.187.52) while show cameras were on 192.168.8.x.
        let mismatch = ShowSubnetAudit.evaluate(localStationIP: "192.168.187.52", cameras: cameras)
        #expect(mismatch == .subnetMismatch(localIP: "192.168.187.52", localPrefix: "192.168.187", expectedPrefix: "192.168.8"))
        #expect(mismatch.isMismatch)
        let msg = mismatch.warningMessage(showSSID: "SHOW")
        #expect(msg?.contains("192.168.187.52") == true)
        #expect(msg?.contains("192.168.8.x") == true)
        #expect(msg?.contains("SHOW") == true)

        // Matching /24 subnet passes cleanly.
        #expect(ShowSubnetAudit.evaluate(localStationIP: "192.168.8.175", cameras: cameras) == .ok)

        // Clears automatically once any camera connects on a new router subnet (never blocks router change).
        let connectedOnNewRouter = [
            SubnetCameraHost(lastKnownHost: "192.168.8.203", isConnected: false),
            SubnetCameraHost(lastKnownHost: "10.0.1.25", isConnected: true),
        ]
        #expect(ShowSubnetAudit.evaluate(localStationIP: "10.0.1.50", cameras: connectedOnNewRouter) == .ok)

        // Missing or malformed Wi-Fi IP reports `.noLocalWiFi`.
        #expect(ShowSubnetAudit.evaluate(localStationIP: nil, cameras: cameras) == .noLocalWiFi)
        #expect(ShowSubnetAudit.evaluate(localStationIP: "fe80::1", cameras: cameras) == .noLocalWiFi)

        // Empty kit or cameras without saved hosts report `.ok`.
        #expect(ShowSubnetAudit.evaluate(localStationIP: "192.168.187.52", cameras: []) == .ok)
        #expect(ShowSubnetAudit.evaluate(localStationIP: "192.168.187.52", cameras: [SubnetCameraHost(lastKnownHost: nil, isConnected: false)]) == .ok)
    }

    @Test("Tapping Connect on multiple offline cameras simultaneously serializes BLE commissioning (max concurrency == 1)")
    @MainActor
    func concurrentConnectsSerializeBLECommissioning() async throws {
        let ble1 = UUID()
        let ble2 = UUID()
        let ble3 = UUID()
        let cam1 = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", bleIdentifier: ble1, lastKnownHost: "192.168.8.203")
        let cam2 = KitCamera(nickname: "Nano", family: .djiStation, modelName: "Osmo Nano", bleIdentifier: ble2, lastKnownHost: "192.168.8.171")
        let cam3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", bleIdentifier: ble3, lastKnownHost: "192.168.8.187")

        let transport = GateTestTransport()
        transport.hostsByBLE = [
            ble1: "192.168.8.203",
            ble2: "192.168.8.171",
            ble3: "192.168.8.187",
        ]
        // Make cam2 fail BLE to prove errors still release the gate for cam3.
        transport.failBLEIDs = [ble2]

        let secrets = InMemorySecretStore()
        try secrets.writeSecret("showpass123", account: StageControllerStore.showPasswordAccount)
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam1, cam2, cam3])),
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Fire all three individual camera Connects concurrently (simulating rapid taps).
        let t1 = Task { @MainActor in await store.connectCamera(cam1.id) }
        let t2 = Task { @MainActor in await store.connectCamera(cam2.id) }
        let t3 = Task { @MainActor in await store.connectCamera(cam3.id) }
        await t1.value
        await t2.value
        await t3.value

        #expect(transport.maxConcurrentBLE == 1)
        #expect(transport.startedOrder.count == 3)
        #expect(store.sessions[cam1.id]?.linkStatus == .connected(host: "192.168.8.203"))
        #expect(store.sessions[cam2.id]?.linkStatus == .disconnected)
        #expect(store.sessions[cam3.id]?.linkStatus == .connected(host: "192.168.8.187"))

        for s in store.orderedSessions { s.disconnect() }
    }

    @Test("Cancelling a queued Bluetooth waiter removes it cleanly without stalling the next caller")
    @MainActor
    func cancelledWaiterDoesNotStallGate() async throws {
        let gate = BluetoothSerialGate()
        var holderFinished = false
        var waiterBStarted = false
        var waiterCCompleted = false
        var releaseA: CheckedContinuation<Void, Never>?
        var aEntered: CheckedContinuation<Void, Never>?
        var bQueued: CheckedContinuation<Void, Never>?
        var cQueued: CheckedContinuation<Void, Never>?

        let taskA = Task { @MainActor in
            try await gate.withExclusiveAccess {
                aEntered?.resume()
                aEntered = nil
                await withCheckedContinuation { cont in
                    releaseA = cont
                }
                holderFinished = true
            }
        }

        // Wait deterministically until taskA holds the gate.
        await withCheckedContinuation { cont in
            if gate.isBusy {
                cont.resume()
            } else {
                aEntered = cont
            }
        }
        #expect(gate.isBusy)

        var bSawWaiting = false
        let taskB = Task { @MainActor in
            try await gate.withExclusiveAccess(
                onWaiting: {
                    bSawWaiting = true
                    bQueued?.resume()
                    bQueued = nil
                },
                operation: { waiterBStarted = true }
            )
        }
        await withCheckedContinuation { cont in
            if bSawWaiting {
                cont.resume()
            } else {
                bQueued = cont
            }
        }

        var cSawWaiting = false
        let taskC = Task { @MainActor in
            try await gate.withExclusiveAccess(
                onWaiting: {
                    cSawWaiting = true
                    cQueued?.resume()
                    cQueued = nil
                },
                operation: { waiterCCompleted = true }
            )
        }
        await withCheckedContinuation { cont in
            if cSawWaiting {
                cont.resume()
            } else {
                cQueued = cont
            }
        }

        // Cancel taskB while deterministically queued behind taskA.
        taskB.cancel()
        do {
            try await taskB.value
            Issue.record("Expected cancelled waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        // Release taskA and confirm taskC completes cleanly.
        releaseA?.resume()
        releaseA = nil

        try await taskA.value
        try await taskC.value
        #expect(holderFinished)
        #expect(!waiterBStarted)
        #expect(waiterCCompleted)
        #expect(!gate.isBusy)
    }

    @Test("Passive HEVC VPS/SPS/PPS latching lets a parameter-set-free Pocket 3 IDR decode immediately when Woodstock opens")
    @MainActor
    func passiveParameterSetLatchingDecodesSubsequentIDR() {
        let controller = LiveVideoStreamController()
        let vps: [UInt8] = [0x00, 0x00, 0x00, 0x01, UInt8(32 << 1), 0x01, 0xAA]
        let sps: [UInt8] = [0x00, 0x00, 0x00, 0x01, UInt8(33 << 1), 0x01, 0xBB]
        let pps: [UInt8] = [0x00, 0x00, 0x00, 0x01, UInt8(34 << 1), 0x01, 0xCC]
        let handshakeAU = vps + sps + pps

        // Before Woodstock opens: passively latch parameter sets without activating decode.
        #expect(controller.state == .idle)
        #expect(controller.latchParameterSetsOnly(handshakeAU))
        #expect(controller.hasLatchedParameterSets)
        #expect(controller.codecLabel == "HEVC")
        #expect(controller.enqueuedFrames == 0)

        // Open Woodstock and feed a Pocket 3-style IDR keyframe WITHOUT inline VPS/SPS/PPS.
        controller.activate()
        let idrOnlyAU: [UInt8] = [0x00, 0x00, 0x00, 0x01, UInt8(19 << 1), 0x01, 0x11, 0x22, 0x33]
        var parser = LiveVideoFrameParser()
        let latched = parser.latchParameterSets(from: handshakeAU)
        #expect(latched)
        let parsed = parser.parse(idrOnlyAU)
        #expect(parsed?.codec == .hevc)
        #expect(parsed?.isKeyframe == true)
        #expect(parsed?.parameterSets.vps == Array(vps.dropFirst(4)))

        // Closing Woodstock on an active datalink preserves latched parameter sets for instant reopen.
        controller.deactivate(preserveParameterSets: true)
        #expect(controller.hasLatchedParameterSets)
        #expect(controller.codecLabel == "HEVC")

        // Full disconnect (`preserveParameterSets: false`) clears parameter sets cleanly.
        controller.deactivate(preserveParameterSets: false)
        #expect(!controller.hasLatchedParameterSets)
        #expect(controller.codecLabel == nil)

        // Thermal pause (`decodeEnabled == false`) still passively latches parameter sets.
        controller.activate()
        controller.applyPolicy(PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true))
        #expect(!controller.ingestAccessUnit(handshakeAU, at: .now()))
        #expect(controller.hasLatchedParameterSets)
        #expect(controller.codecLabel == "HEVC")
    }

    @Test("Warm continuous decoder preserves strict IDR gating and reference chain across Woodstock toggles")
    @MainActor
    func warmContinuousDecodeAndStrictIDRGating() async {
        let sps: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x67, 0x64, 0x00, 0x28]
        let pps: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x68, 0xEE, 0x3C, 0x80]
        let aud: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x09, 0x10]
        let idrAU: [UInt8] = sps + pps + [0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00]
        // H.264 NAL 1 (0x61): first_mb_in_slice=0 (1), slice_type=0 P-slice (1) -> 0xC0
        let pSliceAU: [UInt8] = aud + [0x00, 0x00, 0x00, 0x01, 0x61, 0xC0, 0x00]
        // H.264 NAL 1 (0x61): first_mb_in_slice=0 (1), slice_type=2 I-slice (011) -> 0xB0
        let iSliceAU: [UInt8] = aud + [0x00, 0x00, 0x00, 0x01, 0x61, 0xB0, 0x00]

        // 1. Diagnostic summary reports accurate AVC NAL types and slice types (never HEVC 4,48).
        #expect(LiveVideoFrameParser.diagnosticNALSummary(pSliceAU, knownCodec: .avc) == "1(P),9")
        #expect(LiveVideoFrameParser.diagnosticNALSummary(iSliceAU, knownCodec: .avc) == "1(I),9")
        // Emulation-prevention byte (0x00 0x00 0x03) inside RBSP decodes slice_type=2 cleanly.
        let epbSlice: [UInt8] = [0x61, 0x00, 0x00, 0x03, 0x80, 0x00, 0x30]
        #expect(LiveVideoFrameParser.avcSliceType(epbSlice) == 2)

        // 2. Strict random-access gating never admits P-frames or non-IDR slices before a real IDR.
        var strictParser = LiveVideoFrameParser()
        let latched = strictParser.latchParameterSets(from: sps + pps)
        #expect(latched)
        for _ in 0..<30 {
            let pResult = strictParser.parse(pSliceAU)
            #expect(pResult == nil)
        }
        let nonIDRResult = strictParser.parse(iSliceAU)
        #expect(nonIDRResult == nil)
        let idrResult = strictParser.parse(idrAU)
        #expect(idrResult?.isKeyframe == true)
        let followUpP = strictParser.parse(pSliceAU)
        #expect(followUpP != nil)
        #expect(followUpP?.isKeyframe == false)

        // 3. Warm continuous decoder accepts the opening IDR + P-frames BEFORE Woodstock opens,
        // delivers decoded output across Woodstock off/on toggles without another IDR, and measures
        // stalls strictly from real decoded output (not submission alone).
        final class FakeWarmDecoder: WarmVideoDecoding, @unchecked Sendable {
            var onDeliverOutput: (@MainActor @Sendable (Bool) -> Void)?
            var onFirstOutput: (@MainActor @Sendable (Bool) -> Void)?
            var onDecodeError: (@MainActor @Sendable (Int32) -> Void)?
            var presenting = false
            var emitOutput = true
            var resetCount = 0
            var submittedKeyframes = 0
            var submittedInterFrames = 0
            private var emittedFirst = false

            func setPresenting(_ active: Bool) { presenting = active }
            func reset() { resetCount += 1; emittedFirst = false }
            func submit(_ parsed: LiveVideoFrameParser.ParsedAccessUnit) {
                if parsed.isKeyframe { submittedKeyframes += 1 } else { submittedInterFrames += 1 }
                guard emitOutput else { return }
                let first = !emittedFirst
                emittedFirst = true
                let isPresentingNow = presenting
                if first {
                    MainActor.assumeIsolated { onFirstOutput?(true) }
                }
                MainActor.assumeIsolated { onDeliverOutput?(isPresentingNow) }
            }
        }

        // Standalone AVC IDR (`0x65` without inline SPS/PPS) is recognized once AVC codec is known.
        let standaloneAVCIDR: [UInt8] = [0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84]
        #expect(LiveVideoFrameParser.detectCodec(in: sps + pps) == .avc)
        #expect(LiveVideoFrameParser.containsRandomAccessKeyframe(standaloneAVCIDR, knownCodec: .avc))
        #expect(!LiveVideoFrameParser.containsRandomAccessKeyframe(pSliceAU, knownCodec: .avc))

        @MainActor final class TestClock { var now = MonotonicInstant.now() }
        let clock = TestClock()
        let fakeDecoder = FakeWarmDecoder()
        let controller = LiveVideoStreamController(
            now: { clock.now },
            warmDecoderFactory: { fakeDecoder }
        )
        var resetCallbacks = 0
        controller.onWarmDecoderReset = { resetCallbacks += 1 }
        controller.startWarmDecoding()
        #expect(controller.isWarmDecodingActive)
        #expect(!controller.isPresentationActive)
        #expect(controller.ingestAccessUnit(idrAU, at: clock.now))
        #expect(controller.ingestAccessUnit(pSliceAU, at: clock.now))
        #expect(controller.hasWarmDecodedOutput)
        #expect(!controller.hasRenderedPicture)
        #expect(fakeDecoder.submittedKeyframes == 1)
        #expect(fakeDecoder.submittedInterFrames == 1)

        // Open Woodstock mid-recording -> next P-frame renders immediately with ZERO new IDR!
        controller.setPresentationActive(true)
        #expect(controller.ingestAccessUnit(pSliceAU, at: clock.now))
        #expect(controller.hasRenderedPicture)
        #expect(controller.state == .streaming)

        // Close and reopen Woodstock -> ZERO decoder resets, next P-frame renders again!
        controller.setPresentationActive(false)
        #expect(!controller.hasRenderedPicture)
        #expect(fakeDecoder.resetCount == 0)
        #expect(controller.ingestAccessUnit(pSliceAU, at: clock.now))
        controller.setPresentationActive(true)
        #expect(controller.ingestAccessUnit(pSliceAU, at: clock.now))
        #expect(controller.hasRenderedPicture)
        #expect(fakeDecoder.submittedKeyframes == 1)
        #expect(fakeDecoder.resetCount == 0)

        // Stalled VideoToolbox (submissions continue but no decoded output arrives) triggers `.stalled`.
        fakeDecoder.emitOutput = false
        clock.now = clock.now + .seconds(6)
        #expect(controller.ingestAccessUnit(pSliceAU, at: clock.now))
        #expect(controller.markStalledIfNeeded(now: clock.now, stallThreshold: .seconds(5)))
        #expect(controller.state == .stalled)

        // 4. Thermal policy: continuousDecode keeps full frames on .serious and pauses on .critical.
        let seriousContinuous = PreviewThermalPolicy.policy(for: .serious, paneIndex: 2, continuousDecode: true)
        #expect(seriousContinuous == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        let seriousPeriodic = PreviewThermalPolicy.policy(for: .serious, paneIndex: 2, continuousDecode: false)
        #expect(seriousPeriodic == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: true))
        let criticalContinuous = PreviewThermalPolicy.policy(for: .critical, paneIndex: 0, continuousDecode: true)
        #expect(criticalContinuous == PreviewPanePolicy(decodeEnabled: false, keyframeOnly: true))

        controller.applyPolicy(criticalContinuous)
        #expect(!controller.ingestAccessUnit(pSliceAU, at: clock.now))
        #expect(controller.state == .pausedForThermal)
        #expect(fakeDecoder.resetCount == 1)
        #expect(resetCallbacks == 1)

        // Newly added Pocket 3 session during `.critical` immediately inherits `.critical` pause.
        let thermalStore = StageControllerStore(
            transport: GateTestTransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        thermalStore.applyThermalLevel(.critical)
        let addedOutcome = await thermalStore.addCameraByManualIP(
            host: "192.168.8.120",
            nickname: "Pocket 3",
            role: "FOH",
            modelName: "Osmo Pocket 3"
        )
        #expect(addedOutcome != nil)
        #expect(addedOutcome.flatMap { thermalStore.sessions[$0.camera.id]?.liveVideo.policy.decodeEnabled } == false)

        // Full disconnect (`stopWarmDecoding`) tears down warm mode cleanly.
        controller.stopWarmDecoding()
        #expect(!controller.isWarmDecodingActive)
        #expect(!controller.hasLatchedParameterSets)
    }

    @Test("Storage alert levels classify full/critical/warning cleanly, keep sub-minute seconds, and map 0xD8")
    func storageAlertsAndRefusalMapping() {
        #expect(CameraTelemetry(storageFreeMB: 20_480, storageTotalMB: 65_536, recordRemainingSeconds: 3600).storageAlertLevel == .normal)
        #expect(CameraTelemetry(storageFreeMB: 3000, storageTotalMB: 65_536, recordRemainingSeconds: 1200).storageAlertLevel == .warning)
        #expect(CameraTelemetry(storageFreeMB: 800, storageTotalMB: 65_536, recordRemainingSeconds: 600).storageAlertLevel == .critical)
        #expect(CameraTelemetry(storageFreeMB: 100, storageTotalMB: 65_536, recordRemainingSeconds: 120).storageAlertLevel == .full)
        #expect(CameraTelemetry(storageFreeMB: 0, storageTotalMB: 65_536, recordRemainingSeconds: 0).storageAlertLevel == .full)
        #expect(CameraTelemetry(recordRemainingSeconds: 0).storageAlertLevel == .full)
        #expect(CameraTelemetry(storageFreeMB: 2048, storageTotalMB: 8192).storageUsedFraction == 0.75)
        #expect(CameraTelemetry(storageFreeMB: 0, recordRemainingSeconds: 0).formattedStorageCompact == "0 MB · 0s")
        #expect(CameraTelemetry(storageFreeMB: 300, recordRemainingSeconds: 45).formattedStorageCompact == "300 MB · 45s")
        #expect(CameraTelemetry(storageFreeMB: 2048, recordRemainingSeconds: 90).formattedStorageCompact == "2.0 GB · 1m")

        #expect(DJIStationSession.describeRecordRefusal(.other(0xD8)).contains("Storage full"))
        #expect(DJIStationSession.describeRecordRefusal(.wrongState).contains("0xD9"))
    }
}
