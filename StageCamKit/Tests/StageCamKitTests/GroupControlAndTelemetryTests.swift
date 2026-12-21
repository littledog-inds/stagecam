import Foundation
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam
import Testing
@testable import StageCamKit

@MainActor
private final class GroupTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xA000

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
private final class GroupTestTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var reachableHosts: Set<String> = []
    var handlesByHost: [String: GroupTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var autoConfirmHosts: Set<String> = []
    var refuseStartHosts: Set<String> = []
    var commissionCallCount = 0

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
        let handle = GroupTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let wantRec = frame.payload == [0x01]
            if wantRec && self.refuseStartHosts.contains(host) {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0xDF]
                    ))
                }
                return
            }
            if self.autoConfirmHosts.contains(host) {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                    ))
                    onFrame(makeGroupStatusFrame(recording: wantRec, elapsed: wantRec ? 1 : 0))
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
        commissionCallCount += 1
        return DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private final class InMemoryKitStore: ShowKitPersistence, @unchecked Sendable {
    var stored: ShowKit
    var failSave = false
    struct DiskError: Error, LocalizedError {
        var errorDescription: String? { "Simulated save failure" }
    }
    init(_ kit: ShowKit) { self.stored = kit }
    func load() throws -> ShowKit { stored }
    func save(_ kit: ShowKit) throws {
        if failSave { throw DiskError() }
        stored = kit
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: Int64 = 100
    func now() -> MonotonicInstant { lock.withLock { MonotonicInstant(.seconds(seconds)) } }
    func advance(seconds delta: Int64) { lock.withLock { seconds += delta } }
}

private let verifiedCapabilities: [CameraCapability: CapabilitySupport] = [
    .joinShowNetwork: .confirmed,
    .startStopRecording: .confirmed,
    .recordingState: .confirmed,
]

private func makeGroupStatusFrame(recording: Bool, elapsed: UInt16 = 0, remainingSec: UInt32 = 3600) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[17] = UInt8(remainingSec & 0xFF)
    payload[18] = UInt8((remainingSec >> 8) & 0xFF)
    payload[19] = UInt8((remainingSec >> 16) & 0xFF)
    payload[20] = UInt8((remainingSec >> 24) & 0xFF)
    payload[29] = UInt8(elapsed & 0xFF)
    payload[30] = UInt8((elapsed >> 8) & 0xFF)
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

private func makeBattery0D02Frame(percent: UInt8, milliVolts: UInt16 = 3850, charging: Bool = false) -> Duml.Frame {
    // OpenCine CameraStatusDecoder 0x0D/0x02 (34+ bytes): u16@1 mV (2000..5000), @20 percent, @32 charging.
    var payload = [UInt8](repeating: 0, count: 34)
    payload[1] = UInt8(milliVolts & 0xFF)
    payload[2] = UInt8((milliVolts >> 8) & 0xFF)
    payload[20] = percent
    payload[32] = charging ? 1 : 0
    return Duml.Frame(
        sender: 0x0B,
        receiver: Duml.senderApp,
        seq: 1,
        flags: 0x00,
        cmdSet: 0x0D,
        cmdId: 0x02,
        payload: payload
    )
}

@Suite("Chunk 4 Group Control, Battery ETA & Firmware", .serialized)
struct GroupControlAndTelemetryTests {

    @Test("Start All uses eligibleSubset: skips unverified, connected unknown, busy, rolling, and offline without compensating")
    @MainActor
    func startAllEligibleSubsetExclusionsAndPartialFailure() async {
        let transport = GroupTestTransport()
        transport.reachableHosts = [
            "192.168.8.10", "192.168.8.11", "192.168.8.12",
            "192.168.8.14", "192.168.8.15",
        ]
        transport.autoConfirmHosts = ["192.168.8.10"]
        transport.refuseStartHosts = ["192.168.8.11"]

        let camA = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.10", capabilities: verifiedCapabilities)
        let camB = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.11", capabilities: verifiedCapabilities)
        let camC = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.12", capabilities: verifiedCapabilities)
        let camD = KitCamera(nickname: "Action 6 Offline", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.13", capabilities: verifiedCapabilities)
        let camUnknown = KitCamera(nickname: "Connected Unknown", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.14", capabilities: verifiedCapabilities)
        let camUnverified = KitCamera(nickname: "Unverified Cam", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.15", capabilities: [:])

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryKitStore(ShowKit(showNetworkSSID: "Venue5G", cameras: [camA, camB, camC, camD, camUnknown, camUnverified])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        for id in [camA.id, camB.id, camC.id, camUnknown.id, camUnverified.id] {
            await store.connectCamera(id)
        }

        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.11"]?(makeGroupStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.12"]?(makeGroupStatusFrame(recording: true, elapsed: 45))
        // camUnknown receives NO 0x02/0x80 frame (connected but recording state unknown).
        transport.onFrameByHost["192.168.8.15"]?(makeGroupStatusFrame(recording: false))

        let eligibility = store.groupEligibility
        #expect(eligibility.startCount == 2)
        #expect(eligibility.stopCount == 1)

        let result = await store.startAllEligible()
        #expect(result != nil)
        #expect(result?.confirmedCameraIDs == [camA.id])
        #expect(result?.failedCameraIDs == [camB.id])
        #expect(result?.alreadySatisfiedCameraIDs == [camC.id])
        #expect(Set(result?.exclusions.map(\.id) ?? []) == Set([camD.id, camUnknown.id, camUnverified.id]))
        #expect(store.lastGroupOutcomeSucceeded == false)

        // Excluded cameras (unknown, unverified) and already-rolling Cam C MUST receive ZERO 0x02/0x02 frames.
        for host in ["192.168.8.12", "192.168.8.14", "192.168.8.15"] {
            let recFrames = transport.handlesByHost[host]?.sentFrames.filter {
                $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02
            } ?? []
            #expect(recFrames.isEmpty)
        }
        // Partial failure on Cam B MUST NOT send Stop to Cam A.
        let stopSentToA = transport.handlesByHost["192.168.8.10"]?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        } ?? []
        #expect(stopSentToA.isEmpty)

        for id in [camA.id, camB.id, camC.id, camUnknown.id, camUnverified.id] {
            store.disconnectCamera(id)
        }
    }

    @Test("Stop All binds to exact take epoch, survives SwiftUI dialog dismissal, and rejects new takes or disconnects")
    @MainActor
    func stopAllTakeBindingAndDismissalCapture() async {
        let transport = GroupTestTransport()
        transport.reachableHosts = ["192.168.8.10", "192.168.8.11"]
        transport.autoConfirmHosts = ["192.168.8.10", "192.168.8.11"]

        let camA = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.10", capabilities: verifiedCapabilities)
        let camB = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.11", capabilities: verifiedCapabilities)

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryKitStore(ShowKit(showNetworkSSID: "Venue5G", cameras: [camA, camB])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await store.connectCamera(camA.id)
        await store.connectCamera(camB.id)
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: true, elapsed: 20))
        transport.onFrameByHost["192.168.8.11"]?(makeGroupStatusFrame(recording: true, elapsed: 15))

        // 1. Camera A stops on body and starts a NEW take while dialog is open -> MUST reject stale Stop All!
        let planForOldTake = store.prepareStopAll()
        #expect(planForOldTake?.targetCameraIDs == [camA.id, camB.id])
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: false, elapsed: 0))
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: true, elapsed: 1))

        let rejectedNewTake = await store.confirmStopAll(planForOldTake)
        #expect(rejectedNewTake == nil)
        #expect(store.lastGroupOutcomeSucceeded == false)
        #expect(store.lastGroupSummary?.contains("Cameras changed") == true)

        // 2. Disconnect Cam B while dialog is open -> MUST reject stale Stop All!
        let planBeforeDrop = store.prepareStopAll()
        store.disconnectCamera(camB.id)
        let rejectedDrop = await store.confirmStopAll(planBeforeDrop)
        #expect(rejectedDrop == nil)
        let stopSentSoFar = transport.handlesByHost["192.168.8.10"]?.sentFrames.filter {
            $0.frame.cmdSet == 0x02 && $0.frame.cmdId == 0x02 && $0.frame.payload == [0x00]
        } ?? []
        #expect(stopSentSoFar.isEmpty)

        // 3. Simulate SwiftUI confirmationDialog dismissing (`cancelStopAll()`) BEFORE async Task runs:
        //    passing the synchronously captured plan MUST still stop Cam A cleanly!
        let approvedPlan = store.prepareStopAll()
        #expect(approvedPlan?.targetCameraIDs == [camA.id])
        store.cancelStopAll()
        #expect(store.pendingStopAllPlan == nil)

        let confirmedResult = await store.confirmStopAll(approvedPlan)
        #expect(confirmedResult?.confirmedCameraIDs == [camA.id])
        #expect(store.sessions[camA.id]?.telemetry.recording == .stopped)
        store.disconnectCamera(camA.id)
    }

    @Test("Elapsed-second jitter between 0x02/0x80 and cam_record_time never bumps recordingEpoch or blocks Stop All")
    @MainActor
    func elapsedTimeJitterDoesNotBlockStopAll() async {
        let transport = GroupTestTransport()
        transport.reachableHosts = ["192.168.8.187"]
        transport.autoConfirmHosts = ["192.168.8.187"]

        let pocket3 = KitCamera(
            nickname: "Osmo Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.187",
            capabilities: verifiedCapabilities
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryKitStore(ShowKit(showNetworkSSID: "SHOW", cameras: [pocket3])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        await store.connectCamera(pocket3.id)
        transport.onFrameByHost["192.168.8.187"]?(makeGroupStatusFrame(recording: true, elapsed: 14))
        let initialEpoch = store.sessions[pocket3.id]?.recordingEpoch
        let pending = store.prepareStopAll()
        #expect(pending?.targetCameraIDs == [pocket3.id])

        // Simulate Pocket 3 sending an out-of-phase lower elapsed second (14 -> 13 -> 0) while still recording.
        transport.onFrameByHost["192.168.8.187"]?(makeGroupStatusFrame(recording: true, elapsed: 13))
        transport.onFrameByHost["192.168.8.187"]?(makeGroupStatusFrame(recording: true, elapsed: 0))

        #expect(store.sessions[pocket3.id]?.recordingEpoch == initialEpoch)
        #expect(store.sessions[pocket3.id]?.telemetry.recording == .recording(elapsedSeconds: 14))

        let stopped = await store.confirmStopAll(pending)
        #expect(stopped?.confirmedCameraIDs == [pocket3.id])
        #expect(store.sessions[pocket3.id]?.telemetry.recording == .stopped)
        store.disconnectCamera(pocket3.id)
    }

    @Test("Battery ETA updates only from 0x0D/0x02 frames, decodes voltage, and clears on teardown")
    @MainActor
    func batteryVoltageFreshETAsAndTeardownClear() async {
        let transport = GroupTestTransport()
        transport.reachableHosts = ["192.168.8.10"]
        let clock = TestClock()

        let cam = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.10", capabilities: verifiedCapabilities)
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            now: { clock.now() }
        )

        await session.connect()
        transport.onFrameByHost["192.168.8.10"]?(makeBattery0D02Frame(percent: 80, milliVolts: 3850))
        #expect(session.telemetry.batteryPercent == 80)
        #expect(session.telemetry.batteryMilliVolts == 3850)
        #expect(session.telemetry.batteryEstimatedMinutesRemaining == nil)

        clock.advance(seconds: 120)
        transport.onFrameByHost["192.168.8.10"]?(makeBattery0D02Frame(percent: 78, milliVolts: 3820))
        #expect(session.telemetry.batteryEstimatedMinutesRemaining == 78)

        // Non-battery status frames 90s later MUST NOT inflate the ETA.
        clock.advance(seconds: 90)
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: true, elapsed: 90, remainingSec: 45))
        #expect(session.telemetry.batteryEstimatedMinutesRemaining == 78)
        #expect(session.telemetry.recordRemainingSeconds == 45)

        // After 180s without any battery frame, stale ETA expires to nil.
        clock.advance(seconds: 120)
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: true, elapsed: 210, remainingSec: 30))
        #expect(session.telemetry.batteryEstimatedMinutesRemaining == nil)

        // Disconnect clears connection-scoped battery/firmware telemetry.
        session.disconnect()
        #expect(session.telemetry.batteryPercent == nil)
        #expect(session.telemetry.batteryMilliVolts == nil)
        #expect(session.telemetry.firmware == nil)

        // Alert suppression while charging.
        let prefs = ControllerPreferences(lowBatteryWarningPercent: 25, lowBatteryCriticalPercent: 15)
        #expect(CameraTelemetry(batteryPercent: 15, isCharging: false).batteryAlertLevel(preferences: prefs) == .critical)
        #expect(CameraTelemetry(batteryPercent: 10, isCharging: true).batteryAlertLevel(preferences: prefs) == .normal)
    }

    @Test("FirmwareCatalog handles unlisted models, beta suffixes, GetVersion, and failed-retest baseline preservation")
    @MainActor
    func firmwareCatalogStrictOrderingAndBaselinePreservation() async {
        let catalog = FirmwareCatalog.bundled
        #expect(catalog.status(forModel: "Osmo Pocket 3", reportedFirmware: "01.06.08.04") == .downlevel(reported: "01.06.08.04", latest: "01.06.10.04"))
        #expect(catalog.status(forModel: "Osmo Pocket 3", reportedFirmware: "01.06.10.04") == .current(reported: "01.06.10.04"))
        #expect(catalog.status(forModel: "Osmo Pocket 4 Pro", reportedFirmware: "v01.02.1149") == .current(reported: "01.02.1149"))
        // Unlisted model (non-Pro Pocket 4) MUST NOT falsely claim `.current`.
        #expect(catalog.status(forModel: "Osmo Pocket 4", reportedFirmware: "01.02.0001") == .unlisted(reported: "01.02.0001"))
        // Ambiguous beta suffix or mismatched segment count MUST return `.unlisted` and detect drift.
        #expect(catalog.status(forModel: "Osmo Pocket 3", reportedFirmware: "01.06.10.04-beta") == .unlisted(reported: "01.06.10.04-beta"))
        #expect(catalog.status(forModel: "Osmo Pocket 4 Pro", reportedFirmware: "01.02.11.49") == .unlisted(reported: "01.02.11.49"))
        #expect(FirmwareCatalog.hasDriftedSinceTest(reported: "01.06.10.04-beta", tested: "01.06.10.04"))
        #expect(!FirmwareCatalog.hasDriftedSinceTest(reported: "01.06.10.04", tested: "01.06.10.04"))

        // Failed retest after firmware upgrade MUST preserve previous `firmwareWhenTested` baseline.
        let transport = GroupTestTransport()
        transport.reachableHosts = ["192.168.8.10"]
        transport.refuseStartHosts = ["192.168.8.10"]
        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.10",
            capabilities: verifiedCapabilities,
            firmwareWhenTested: "01.06.08.04"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect()
        let versionQueries = transport.handlesByHost["192.168.8.10"]?.sentFrames.filter {
            $0.frame.cmdSet == 0x00 && $0.frame.cmdId == 0x00
        } ?? []
        #expect(versionQueries.count == 1)

        // Camera reports upgraded firmware 01.06.10.04, then fails 3 s test -> baseline stays 01.06.08.04!
        let payload = Array("dji\0Pocket3\001.06.10.04\0".utf8)
        transport.onFrameByHost["192.168.8.10"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
            flags: 0xC0, cmdSet: 0x00, cmdId: 0x00, payload: payload
        ))
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: false))
        #expect(session.telemetry.firmware == "01.06.10.04")
        let retestPassed = await session.runCapabilityTest()
        #expect(!retestPassed)
        #expect(session.camera.firmwareWhenTested == "01.06.08.04")
        #expect(FirmwareCatalog.hasDriftedSinceTest(reported: session.telemetry.firmware, tested: session.camera.firmwareWhenTested))
        session.disconnect()
    }

    @Test("ShowKit decodes legacy JSON without preferences and updatePreferences rolls back on failure")
    @MainActor
    func preferencesBackwardsCompatibilityAndKeepAwake() throws {
        let legacyJSON = Data("""
        {"showNetworkSSID":"SHOW","cameras":[]}
        """.utf8)
        let decoded = try JSONDecoder().decode(ShowKit.self, from: legacyJSON)
        #expect(decoded.showNetworkSSID == "SHOW")
        #expect(decoded.preferences == ControllerPreferences())

        let normalized = ControllerPreferences(lowBatteryWarningPercent: 15, lowBatteryCriticalPercent: 25)
        #expect(normalized.lowBatteryWarningPercent == 15)
        #expect(normalized.lowBatteryCriticalPercent == 10)

        let transport = GroupTestTransport()
        let persistence = InMemoryKitStore(ShowKit(showNetworkSSID: "Venue5G", cameras: []))
        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(!store.shouldKeepScreenAwake)

        #expect(store.updatePreferences { $0.lowBatteryWarningPercent = 30 })
        #expect(store.kit.preferences.lowBatteryWarningPercent == 30)

        persistence.failSave = true
        #expect(!store.updatePreferences { $0.lowBatteryWarningPercent = 45 })
        #expect(store.kit.preferences.lowBatteryWarningPercent == 30)
        #expect(store.lastError?.contains("Simulated save failure") == true)
    }

    @Test("BLE commissioning refuses cameras that are already connected or recording")
    @MainActor
    func commissioningProtectsActiveAndRecordingCameras() async {
        let bleID = UUID()
        let cam = KitCamera(
            nickname: "Pocket 3",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            bleIdentifier: bleID,
            lastKnownHost: "192.168.8.10",
            capabilities: verifiedCapabilities
        )
        let transport = GroupTestTransport()
        transport.reachableHosts = ["192.168.8.10"]
        transport.autoConfirmHosts = ["192.168.8.10"]

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryKitStore(ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let session = store.sessions[cam.id]!
        await session.connect()
        transport.onFrameByHost["192.168.8.10"]?(makeGroupStatusFrame(recording: false))

        let sighted = DJIDiscoveredCamera(
            id: bleID,
            name: "OsmoPocket3-ABC",
            modelName: "Osmo Pocket 3",
            modelId: 0x0020
        )

        // Connected idle camera must not be re-commissioned (could trigger AP reset).
        let connectedOutcome = await store.addCameraByCommissioning(sighted, nickname: "Pocket 3", role: "Wide")
        #expect(connectedOutcome == nil)
        #expect(transport.commissionCallCount == 0)
        #expect(store.lastError?.contains("already connected") == true)

        // Recording camera must also be protected with an explicit stop-first message.
        _ = await session.startRecording()
        #expect(session.telemetry.recording.isConfirmedRecording)
        let recordingOutcome = await store.addCameraByCommissioning(sighted, nickname: "Pocket 3", role: "Wide")
        #expect(recordingOutcome == nil)
        #expect(transport.commissionCallCount == 0)
        #expect(store.lastError?.contains("currently recording") == true)

        session.disconnect()
    }
}
