import Foundation
import Observation
import OpenCineCore
import OpenCineDJI
import OpenCineMulticam
import Testing
@testable import StageCamKit

@MainActor
private final class WakeTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    private var nextSeq: UInt16 = 0xA000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append((seq, frame))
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
private final class WakeTestTransport: DJIStationTransport {
    var reachableHosts: Set<String> = []
    var handlesByHost: [String: WakeTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { "192.168.8.126" }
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
        let handle = WakeTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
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

private final class WakeInMemoryKitStore: ShowKitPersistence, @unchecked Sendable {
    var stored: ShowKit
    init(_ kit: ShowKit) { self.stored = kit }
    func load() throws -> ShowKit { stored }
    func save(_ kit: ShowKit) throws { stored = kit }
}

private func makeWakeStatusFrame(recording: Bool, elapsed: UInt16 = 0) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[17] = 0x10
    payload[18] = 0x0E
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

@Suite("Screen Wake & Background Protection (#206)")
@MainActor
struct ScreenWakeAndBackgroundTests {
    @Test("ScreenWakeController cycles false->true on rising edge, foreground reassert, and watchdog recovery")
    func screenWakeControllerLifecycleAndRecovery() {
        var appliedHistory: [Bool] = []
        var systemValue = false
        var logs: [(String, ActivityLogSeverity)] = []

        let controller = ScreenWakeController(
            setIdleTimerDisabled: { next in
                appliedHistory.append(next)
                systemValue = next
            },
            readIdleTimerDisabled: { systemValue },
            log: { message, severity in
                logs.append((message, severity))
            }
        )

        // Idle start -> no wake assertion.
        controller.update(shouldKeepAwake: false, sceneActive: true, reason: nil)
        #expect(appliedHistory.isEmpty)
        #expect(!controller.isAppliedAwake)

        // Working while active -> explicit false->true SpringBoard refresh.
        controller.update(shouldKeepAwake: true, sceneActive: true, reason: "recording")
        #expect(appliedHistory == [false, true])
        #expect(systemValue == true)
        #expect(controller.assertCount == 1)

        // Foreground re-activation after Control Center / alert -> fresh false->true refresh.
        appliedHistory.removeAll()
        controller.reassertIfNeededForForegroundActivation()
        #expect(appliedHistory == [false, true])
        #expect(controller.assertCount == 2)

        // External subsystem clears UIApplication.isIdleTimerDisabled behind our back -> watchdog restores.
        appliedHistory.removeAll()
        systemValue = false
        controller.verifyWhileActive()
        #expect(appliedHistory == [false, true])
        #expect(systemValue == true)
        #expect(controller.watchdogRecoveryCount == 1)
        #expect(logs.contains(where: { $0.1 == .warning && $0.0.contains("watchdog") }))

        // Resign active releases wake lock; returning re-asserts cleanly.
        appliedHistory.removeAll()
        controller.handleWillResignActive()
        #expect(appliedHistory == [false])
        #expect(!controller.isAppliedAwake)

        appliedHistory.removeAll()
        controller.reassertIfNeededForForegroundActivation()
        #expect(appliedHistory == [false, true])
        #expect(controller.isAppliedAwake)

        // Retire releases wake lock.
        appliedHistory.removeAll()
        controller.retire()
        #expect(appliedHistory == [false])
        #expect(!controller.isAppliedAwake)
    }

    @Test("shouldKeepScreenAwake covers connecting, scanning, sound check, offload, and mandatory recording")
    func storeWorkingStatesKeepScreenAwake() async throws {
        let cam = KitCamera(
            nickname: "Action 6",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.108",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = WakeTestTransport()
        transport.reachableHosts = ["192.168.8.108"]

        let store = StageControllerStore(
            transport: transport,
            persistence: WakeInMemoryKitStore(ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Completely idle -> allows sleep.
        #expect(!store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == nil)

        // Connecting All / Scanning / Sound Check keep awake while preference is on.
        store.isConnectingAll = true
        #expect(store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == "connecting")
        store.isConnectingAll = false

        store.isScanningBLE = true
        #expect(store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == "scanning")
        store.isScanningBLE = false

        store.setSoundCheckActive(true)
        #expect(store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == "sound-check")
        store.setSoundCheckActive(false)
        #expect(!store.shouldKeepScreenAwake)

        // Connect camera -> awake ("connected").
        let session = try #require(store.sessions[cam.id])
        await session.connect()
        #expect(store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == "connected")

        // Turning preference OFF while connected idle allows sleep.
        #expect(store.updatePreferences { $0.keepScreenAwake = false })
        #expect(!store.shouldKeepScreenAwake)

        // Active Media Offload overrides preference=false to protect file transfers.
        store.mediaOffload.hasActiveTransfers = true
        #expect(store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == "media-offload")
        store.mediaOffload.hasActiveTransfers = false
        #expect(!store.shouldKeepScreenAwake)

        // Confirmed recording overrides preference=false so iPad never sleeps mid-take.
        transport.onFrameByHost["192.168.8.108"]?(makeWakeStatusFrame(recording: true, elapsed: 5))
        #expect(store.shouldKeepScreenAwake)
        #expect(store.screenWakeReason == "recording")

        // 1 Hz elapsed-seconds tick MUST NOT invalidate `shouldKeepScreenAwake` observers.
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking {
            _ = store.shouldKeepScreenAwake
            _ = store.screenWakeReason
        } onChange: {
            flag.fired = true
        }
        transport.onFrameByHost["192.168.8.108"]?(makeWakeStatusFrame(recording: true, elapsed: 6))
        #expect(flag.fired == false)
    }

    @Test("setAppInBackground suspends local preview decoding without dropping links or stopping recording")
    func backgroundSuspendsPreviewDecodersSafely() async throws {
        let cam = KitCamera(
            nickname: "Action 6",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.108",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = WakeTestTransport()
        transport.reachableHosts = ["192.168.8.108"]

        let store = StageControllerStore(
            transport: transport,
            persistence: WakeInMemoryKitStore(ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = try #require(store.sessions[cam.id])
        await session.connect()
        transport.onFrameByHost["192.168.8.108"]?(makeWakeStatusFrame(recording: true, elapsed: 10))
        let sentCountBefore = transport.handlesByHost["192.168.8.108"]?.sentFrames.count ?? 0
        session.liveVideo.activate()
        #expect(!session.liveVideo.isBackgroundSuspended)

        store.setAppInBackground(true)
        #expect(store.previewCoordinator.isAppInBackground)
        #expect(session.liveVideo.isBackgroundSuspended)
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect((transport.handlesByHost["192.168.8.108"]?.sentFrames.count ?? 0) == sentCountBefore)

        store.setAppInBackground(false)
        #expect(!store.previewCoordinator.isAppInBackground)
        #expect(!session.liveVideo.isBackgroundSuspended)
        #expect(session.liveVideo.state == .waitingForKeyframe)
    }
}
