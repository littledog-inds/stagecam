#if DEBUG
import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Launch-argument scenes for deterministic iPad Simulator documentation screenshots.
/// Compiled only in Debug builds so zero demo code ships in Release binaries.
public enum ScreenshotDemoScene: String, Sendable {
    case ready
    case recording
    case preferences
    case woodstock

    public static func fromProcessArguments(_ args: [String] = ProcessInfo.processInfo.arguments) -> ScreenshotDemoScene? {
        guard let idx = args.firstIndex(of: "--screenshot-demo"),
              idx + 1 < args.count
        else { return nil }
        return ScreenshotDemoScene(rawValue: args[idx + 1])
    }
}

@MainActor
public enum ScreenshotDemoBootstrap {
    private struct CameraFixture {
        let nickname: String
        let role: String
        let modelName: String
        let host: String
        let firmware: String
        let firmwareWhenTested: String
        let batteryPercent: Int
        let batteryMilliVolts: Int
        let estimatedMinutes: Int
        let recordRemainingSec: Int
        let elapsedSec: Int
        let linkHealth: LinkHealth
        let datagramsPerSecond: Int
        let bytesPerSecond: Int
        let rttMs: Int
        let audioLeftDB: Double
        let audioRightDB: Double
        let videoResolution: VideoResolution
        let frameRate: Double
        let colorMode: ColorMode
        let zoomFactor: Double?
    }

    private static let fixtures: [CameraFixture] = [
        CameraFixture(
            nickname: "Pocket 4 Pro",
            role: "FOH Wide",
            modelName: "Osmo Pocket 4 Pro",
            host: "192.168.8.101",
            firmware: "01.02.1149",
            firmwareWhenTested: "01.02.1149",
            batteryPercent: 88,
            batteryMilliVolts: 4100,
            estimatedMinutes: 105,
            recordRemainingSec: 8040,
            elapsedSec: 522,
            linkHealth: .good,
            datagramsPerSecond: 40,
            bytesPerSecond: 43_008,
            rttMs: 14,
            audioLeftDB: -18.0,
            audioRightDB: -16.5,
            videoResolution: .p4K,
            frameRate: 30,
            colorMode: .dLog,
            zoomFactor: 1.0
        ),
        CameraFixture(
            nickname: "Pocket 3",
            role: "Center Stage",
            modelName: "Osmo Pocket 3",
            host: "192.168.8.102",
            firmware: "01.06.10.04",
            firmwareWhenTested: "01.06.10.04",
            batteryPercent: 74,
            batteryMilliVolts: 3960,
            estimatedMinutes: 72,
            recordRemainingSec: 7080,
            elapsedSec: 522,
            linkHealth: .good,
            datagramsPerSecond: 40,
            bytesPerSecond: 38_912,
            rttMs: 18,
            audioLeftDB: -21.0,
            audioRightDB: -20.0,
            videoResolution: .p4K,
            frameRate: 30,
            colorMode: .dLogM,
            zoomFactor: 2.0
        ),
        CameraFixture(
            nickname: "Osmo Nano",
            role: "Stage Right",
            modelName: "Osmo Nano",
            host: "192.168.8.103",
            firmware: "01.01.27.51",
            firmwareWhenTested: "01.01.27.51",
            batteryPercent: 61,
            batteryMilliVolts: 3870,
            estimatedMinutes: 46,
            recordRemainingSec: 3900,
            elapsedSec: 522,
            linkHealth: .good,
            datagramsPerSecond: 38,
            bytesPerSecond: 31_744,
            rttMs: 22,
            audioLeftDB: -25.0,
            audioRightDB: -24.0,
            videoResolution: .p4K,
            frameRate: 30,
            colorMode: .normal,
            zoomFactor: nil
        ),
        CameraFixture(
            nickname: "Action 6",
            role: "Stage Left",
            modelName: "Osmo Action 6",
            host: "192.168.8.104",
            firmware: "01.06.00.12",
            firmwareWhenTested: "01.06.00.12",
            batteryPercent: 21,
            batteryMilliVolts: 3660,
            estimatedMinutes: 18,
            recordRemainingSec: 6000,
            elapsedSec: 522,
            linkHealth: .fair,
            datagramsPerSecond: 32,
            bytesPerSecond: 28_672,
            rttMs: 36,
            audioLeftDB: -19.5,
            audioRightDB: -18.5,
            videoResolution: .p4K,
            frameRate: 30,
            colorMode: .dLogM,
            zoomFactor: nil
        ),
    ]

    public static func makeStore(scene: ScreenshotDemoScene) -> (StageControllerStore, @MainActor () async -> Void) {
        let verifiedCaps: [CameraCapability: CapabilitySupport] = [
            .discover: .confirmed,
            .pair: .confirmed,
            .joinShowNetwork: .confirmed,
            .startStopRecording: .confirmed,
            .recordingState: .confirmed,
        ]
        let cameras = fixtures.map { f in
            KitCamera(
                nickname: f.nickname,
                role: f.role,
                family: .djiStation,
                modelName: f.modelName,
                lastKnownHost: f.host,
                capabilities: verifiedCaps,
                firmwareWhenTested: f.firmwareWhenTested
            )
        }
        let kit = ShowKit(
            showNetworkSSID: "SHOW",
            cameras: cameras,
            preferences: ControllerPreferences(
                lowBatteryWarningPercent: 25,
                lowBatteryCriticalPercent: 15,
                lowBatteryHapticEnabled: true,
                keepScreenAwake: true,
                woodstockAsymmetricLayout: true
            )
        )
        let transport = DemoStationTransport(hosts: Set(fixtures.map(\.host)))
        let secrets = DemoSecretStore(initial: [StageControllerStore.showPasswordAccount: "show-pass"])
        let store = StageControllerStore(
            transport: transport,
            persistence: DemoKitPersistence(kit),
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: InMemoryGearInventoryStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let populate: @MainActor () async -> Void = {
            let isRecording = (scene == .recording || scene == .woodstock)
            for fixture in fixtures {
                guard let cam = store.kit.cameras.first(where: { $0.lastKnownHost == fixture.host }),
                      let session = store.sessions[cam.id]
                else { continue }
                await session.connect(explicitHost: fixture.host, allowBLEFallback: false)
                if let deliver = transport.onFrameByHost[fixture.host] {
                    let versionPayload = Array("dji\0\(fixture.modelName)\0\(fixture.firmware)\0".utf8)
                    deliver(Duml.Frame(
                        sender: Duml.rxCamera,
                        receiver: Duml.senderApp,
                        seq: 1,
                        flags: 0xC0,
                        cmdSet: 0x00,
                        cmdId: 0x00,
                        payload: versionPayload
                    ))
                    deliver(makeStatusFrame(
                        recording: isRecording,
                        elapsedSec: isRecording ? fixture.elapsedSec : 0,
                        remainingSec: fixture.recordRemainingSec
                    ))
                    deliver(makeBatteryFrame(
                        percent: fixture.batteryPercent,
                        milliVolts: fixture.batteryMilliVolts
                    ))
                    if session.hasMultipleOpticalLenses {
                        let fovRaw = CamFov.rawAt1x
                        let fovBytes: [UInt8] = [
                            UInt8(fovRaw & 0xFF),
                            UInt8((fovRaw >> 8) & 0xFF),
                            UInt8((fovRaw >> 16) & 0xFF),
                            UInt8((fovRaw >> 24) & 0xFF),
                        ]
                        deliver(Duml.Frame(
                            sender: Duml.rxCamera,
                            receiver: Duml.senderApp,
                            seq: 4,
                            flags: 0x00,
                            cmdSet: 0x00,
                            cmdId: 0x99,
                            payload: SubscribePush.pack(name: "cam_fov", value: fovBytes)
                        ))
                    }
                }
                session.applyDemoOverlay(
                    audioLevels: AudioChannelLevel(leftDBFS: fixture.audioLeftDB, rightDBFS: fixture.audioRightDB),
                    linkMetrics: CameraLinkMetrics(
                        health: fixture.linkHealth,
                        datagramsPerSecond: fixture.datagramsPerSecond,
                        bytesPerSecond: fixture.bytesPerSecond,
                        lastCommandRTTMs: fixture.rttMs,
                        receiveErrors: 0
                    ),
                    estimatedBatteryMinutes: fixture.estimatedMinutes,
                    videoResolution: fixture.videoResolution,
                    frameRate: fixture.frameRate,
                    colorMode: fixture.colorMode,
                    zoomFactor: fixture.zoomFactor
                )
            }
        }
        return (store, populate)
    }

    private static func makeStatusFrame(recording: Bool, elapsedSec: Int, remainingSec: Int) -> Duml.Frame {
        var payload = [UInt8](repeating: 0, count: 58)
        payload[0] = recording ? 0x81 : 0x01
        let rem = UInt32(remainingSec)
        payload[17] = UInt8(rem & 0xFF)
        payload[18] = UInt8((rem >> 8) & 0xFF)
        payload[19] = UInt8((rem >> 16) & 0xFF)
        payload[20] = UInt8((rem >> 24) & 0xFF)
        let el = UInt16(min(elapsedSec, Int(UInt16.max)))
        payload[29] = UInt8(el & 0xFF)
        payload[30] = UInt8((el >> 8) & 0xFF)
        payload[57] = 0x01
        return Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 2,
            flags: 0x00,
            cmdSet: 0x02,
            cmdId: 0x80,
            payload: payload
        )
    }

    private static func makeBatteryFrame(percent: Int, milliVolts: Int) -> Duml.Frame {
        var payload = [UInt8](repeating: 0, count: 36)
        let mv = UInt16(milliVolts)
        payload[1] = UInt8(mv & 0xFF)
        payload[2] = UInt8((mv >> 8) & 0xFF)
        payload[20] = UInt8(percent)
        payload[32] = 0 // discharging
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
}

@MainActor
private final class DemoDatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    private var nextSeq: UInt16 = 0x1000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics {
        DJIDatalinkMetrics(receivedDatagrams: 40, receiveErrors: 0, lastDatagramAge: 0.05)
    }

    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class DemoStationTransport: DJIStationTransport {
    let hosts: Set<String>
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    init(hosts: Set<String>) { self.hosts = hosts }

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { hosts.contains(host) }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        onFrameByHost[host] = onFrame
        return DemoDatalinkHandle(host: host)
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

private final class DemoKitPersistence: ShowKitPersistence, @unchecked Sendable {
    var stored: ShowKit
    init(_ kit: ShowKit) { self.stored = kit }
    func load() throws -> ShowKit { stored }
    func save(_ kit: ShowKit) throws { stored = kit }
}

private final class DemoSecretStore: SecretStore, @unchecked Sendable {
    var storage: [String: String]
    init(initial: [String: String]) { self.storage = initial }
    func readSecret(account: String) throws -> String? { storage[account] }
    func writeSecret(_ value: String, account: String) throws { storage[account] = value }
    func deleteSecret(account: String) throws { storage.removeValue(forKey: account) }
}
#endif
