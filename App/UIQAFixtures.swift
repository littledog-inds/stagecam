#if DEBUG
import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
import StageCamKit

/// Deterministic launch-argument scenarios for automated XCUITest layout, clipping,
/// accessibility, and end-to-end interaction QA (`StageCamUITests`).
/// Compiled strictly in Debug builds so zero QA fixture code ships in Release binaries.
enum UIQAScenario: String, CaseIterable, Sendable {
    case disconnected = "disconnected"
    case previewCollapsed = "preview-collapsed"
    case previewExpanded = "preview-expanded"
    case recording = "recording"
    case recordingDim = "recording-dim"
    case alertsCharging = "alerts-charging"
    case controlsList = "controls-list"
    case woodstock = "woodstock"
    case preferences = "preferences"
}

struct UIQAConfiguration: Sendable, Equatable {
    let scenario: UIQAScenario
    let layoutOverride: ControlsLayoutStyle?
    let dimModeOverride: Bool

    static func fromProcessArguments(_ args: [String] = ProcessInfo.processInfo.arguments) -> UIQAConfiguration? {
        var rawScenario: String?
        var layoutOverride: ControlsLayoutStyle?
        var dimModeOverride = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            if let value = arg.stripPrefix("--ui-qa-scenario=") {
                rawScenario = value
            } else if arg == "--ui-qa-scenario", i + 1 < args.count {
                rawScenario = args[i + 1]
                i += 1
            } else if let layoutRaw = arg.stripPrefix("--ui-qa-layout=") {
                layoutOverride = ControlsLayoutStyle(rawValue: layoutRaw)
            } else if arg == "--ui-qa-dim-mode" {
                dimModeOverride = true
            }
            i += 1
        }

        guard let rawScenario, let scenario = UIQAScenario(rawValue: rawScenario) else {
            return nil
        }
        return UIQAConfiguration(
            scenario: scenario,
            layoutOverride: layoutOverride,
            dimModeOverride: dimModeOverride
        )
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}

@MainActor
enum UIQABootstrap {
    enum InitialLinkState: Sendable {
        case connected
        case disconnected
        case connecting
    }

    struct CameraSpec: Sendable {
        let nickname: String
        let role: String
        let modelName: String
        let modelId: Int
        let host: String
        let firmware: String
        let initialLink: InitialLinkState
        let recording: Bool
        let elapsedSec: Int
        let batteryPercent: Int
        let batteryMilliVolts: Int
        let isCharging: Bool
        let estimatedMinutes: Int
        let totalStorageMB: UInt32
        let freeStorageMB: UInt32
        let recordRemainingSec: Int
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

    static func makeStore(
        configuration: UIQAConfiguration
    ) -> (StageControllerStore, @MainActor () async -> Void) {
        let specs = cameraSpecs(for: configuration.scenario)
        let verifiedCaps: [CameraCapability: CapabilitySupport] = [
            .discover: .confirmed,
            .pair: .confirmed,
            .joinShowNetwork: .confirmed,
            .startStopRecording: .confirmed,
            .recordingState: .confirmed,
        ]
        let cameras = specs.map { spec in
            KitCamera(
                nickname: spec.nickname,
                role: spec.role,
                family: .djiStation,
                modelName: spec.modelName,
                modelId: spec.modelId,
                lastKnownHost: spec.host,
                capabilities: verifiedCaps,
                firmwareWhenTested: spec.firmware
            )
        }

        let effectiveLayout: ControlsLayoutStyle
        if let override = configuration.layoutOverride {
            effectiveLayout = override
        } else if configuration.scenario == .controlsList {
            effectiveLayout = .list
        } else {
            effectiveLayout = .asymmetric
        }

        let isDimmed = configuration.dimModeOverride || configuration.scenario == .recordingDim
        let defaultInfoExpanded = (configuration.scenario == .previewExpanded)

        var visibility = CameraCardTelemetryVisibility.default
        visibility.defaultInfoExpanded = defaultInfoExpanded

        let preferences = ControllerPreferences(
            lowBatteryWarningPercent: 25,
            lowBatteryCriticalPercent: 15,
            lowBatteryHapticEnabled: false,
            keepScreenAwake: true,
            woodstockAsymmetricLayout: (effectiveLayout == .asymmetric),
            auditoriumDimModeEnabled: isDimmed,
            autoShowInlinePreviewOnConnect: true,
            cardTelemetryVisibility: visibility
        )

        let kit = ShowKit(
            showNetworkSSID: "SHOW",
            cameras: cameras,
            preferences: preferences
        )

        let hangingHosts = Set(specs.filter { $0.initialLink == .connecting }.map(\.host))
        let transport = UIQAStationTransport(
            specsByHost: Dictionary(uniqueKeysWithValues: specs.map { ($0.host, $0) }),
            hangingHosts: hangingHosts
        )
        let persistence = InMemoryShowKitStore(initial: kit)
        let secrets = InMemorySecretStore()
        try? secrets.writeSecret("show-pass", account: StageControllerStore.showPasswordAccount)

        let isolatedLogURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-ui-qa-session-\(UUID().uuidString).log")
        let isolatedActivityLog = SessionLogStore(
            fileURL: isolatedLogURL,
            hydrateFromDisk: false,
            mirrorToOSLog: false
        )

        let store = StageControllerStore(
            transport: transport,
            persistence: persistence,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            gearInventoryPersistence: InMemoryGearInventoryStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            activityLog: isolatedActivityLog
        )

        transport.onConnectedHost = { [weak store] host in
            guard let store,
                  let spec = specs.first(where: { $0.host == host }),
                  let cam = store.kit.cameras.first(where: { $0.lastKnownHost == host }),
                  let session = store.sessions[cam.id]
            else { return }
            applyOverlay(spec: spec, to: session)
        }

        let populate: @MainActor () async -> Void = {
            for spec in specs {
                guard let cam = store.kit.cameras.first(where: { $0.lastKnownHost == spec.host }),
                      let session = store.sessions[cam.id]
                else { continue }

                switch spec.initialLink {
                case .connected:
                    await session.connect(explicitHost: spec.host, allowBLEFallback: false)
                    transport.deliverInitialFrames(for: spec)
                    applyOverlay(spec: spec, to: session)

                case .connecting:
                    // Start a suspended connection attempt so the Cancel pill is visible and interactive.
                    Task { @MainActor in
                        await session.connect(explicitHost: spec.host, allowBLEFallback: false)
                    }

                case .disconnected:
                    break
                }
            }
        }

        return (store, populate)
    }

    private static func applyOverlay(spec: CameraSpec, to session: DJIStationSession) {
        session.applyDemoOverlay(
            audioLevels: AudioChannelLevel(leftDBFS: spec.audioLeftDB, rightDBFS: spec.audioRightDB),
            linkMetrics: CameraLinkMetrics(
                health: spec.linkHealth,
                datagramsPerSecond: spec.datagramsPerSecond,
                bytesPerSecond: spec.bytesPerSecond,
                lastCommandRTTMs: spec.rttMs,
                receiveErrors: 0
            ),
            estimatedBatteryMinutes: spec.estimatedMinutes,
            videoResolution: spec.videoResolution,
            frameRate: spec.frameRate,
            colorMode: spec.colorMode,
            zoomFactor: spec.zoomFactor
        )
    }

    private static func cameraSpecs(for scenario: UIQAScenario) -> [CameraSpec] {
        let isRecording = (scenario == .recording || scenario == .recordingDim || scenario == .woodstock)
        let isDisconnected = (scenario == .disconnected)
        let isAlerts = (scenario == .alertsCharging)

        return [
            CameraSpec(
                nickname: "Pocket 4 Pro",
                role: "FOH Wide",
                modelName: "Osmo Pocket 4 Pro",
                modelId: 0x0022,
                host: "192.168.8.101",
                firmware: "01.02.1149",
                initialLink: isDisconnected ? .disconnected : .connected,
                recording: isRecording,
                elapsedSec: isRecording ? 522 : 0,
                batteryPercent: 88,
                batteryMilliVolts: 4100,
                isCharging: isAlerts,
                estimatedMinutes: 105,
                totalStorageMB: 256_000,
                freeStorageMB: 192_000,
                recordRemainingSec: 8_040,
                linkHealth: .good,
                datagramsPerSecond: 40,
                bytesPerSecond: 43_008,
                rttMs: 14,
                audioLeftDB: -18.0,
                audioRightDB: -16.5,
                videoResolution: .p4K,
                frameRate: 30,
                colorMode: .normal,
                zoomFactor: 1.0
            ),
            CameraSpec(
                nickname: "Pocket 3",
                role: "Center Stage",
                modelName: "Osmo Pocket 3",
                modelId: 0x0020,
                host: "192.168.8.102",
                firmware: "01.06.10.04",
                initialLink: isDisconnected ? .connecting : .connected,
                recording: isRecording,
                elapsedSec: isRecording ? 522 : 0,
                batteryPercent: isAlerts ? 18 : 74,
                batteryMilliVolts: isAlerts ? 3640 : 3960,
                isCharging: false,
                estimatedMinutes: isAlerts ? 14 : 72,
                totalStorageMB: 128_000,
                freeStorageMB: 96_000,
                recordRemainingSec: 7_080,
                linkHealth: .good,
                datagramsPerSecond: 40,
                bytesPerSecond: 38_912,
                rttMs: 18,
                audioLeftDB: -21.0,
                audioRightDB: -20.0,
                videoResolution: .p4K,
                frameRate: 30,
                colorMode: .normal,
                zoomFactor: 1.0
            ),
            CameraSpec(
                nickname: "Osmo Nano",
                role: "Stage Right",
                modelName: "Osmo Nano",
                modelId: 0x0019,
                host: "192.168.8.103",
                firmware: "01.01.27.51",
                initialLink: isDisconnected ? .disconnected : .connected,
                recording: isRecording,
                elapsedSec: isRecording ? 522 : 0,
                batteryPercent: isAlerts ? 11 : 61,
                batteryMilliVolts: isAlerts ? 3560 : 3870,
                isCharging: false,
                estimatedMinutes: isAlerts ? 7 : 46,
                totalStorageMB: 64_000,
                freeStorageMB: isAlerts ? 350 : 42_000,
                recordRemainingSec: isAlerts ? 120 : 3_900,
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
            CameraSpec(
                nickname: "Action 6",
                role: "Stage Left",
                modelName: "Osmo Action 6",
                modelId: 0x0018,
                host: "192.168.8.104",
                firmware: "01.06.00.12",
                initialLink: isDisconnected ? .disconnected : .connected,
                recording: isRecording,
                elapsedSec: isRecording ? 522 : 0,
                batteryPercent: isAlerts ? 72 : 54,
                batteryMilliVolts: 3890,
                isCharging: false,
                estimatedMinutes: 58,
                totalStorageMB: 128_000,
                freeStorageMB: isAlerts ? 512 : 84_000,
                recordRemainingSec: isAlerts ? 180 : 6_000,
                linkHealth: .fair,
                datagramsPerSecond: 32,
                bytesPerSecond: 28_672,
                rttMs: 36,
                audioLeftDB: -19.5,
                audioRightDB: -18.5,
                videoResolution: .p4K,
                frameRate: 30,
                colorMode: .normal,
                zoomFactor: nil
            ),
        ]
    }
}

// MARK: - Interactive Mock DJI Station Transport for XCUITest

@MainActor
private final class UIQADatalinkHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: (@MainActor (UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0x2000

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(seq, frame)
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
private final class UIQAStationTransport: DJIStationTransport {
    private let specsByHost: [String: UIQABootstrap.CameraSpec]
    private var hangingHosts: Set<String>
    private var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    private var recordingByHost: [String: Bool] = [:]
    var onConnectedHost: (@MainActor (String) -> Void)?

    private static let knownZoomFactors: [Double] = [1.0, 2.0, 3.0, 4.0, 6.0, 12.0, 18.0]

    init(specsByHost: [String: UIQABootstrap.CameraSpec], hangingHosts: Set<String>) {
        self.specsByHost = specsByHost
        self.hangingHosts = hangingHosts
        for (host, spec) in specsByHost {
            self.recordingByHost[host] = spec.recording
        }
    }

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { specsByHost[host] != nil }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        if hangingHosts.contains(host) {
            // Keep linkStatus == .connecting until the user taps Cancel (which cancels the connect task).
            try await Task.sleep(for: .seconds(600))
            throw CancellationError()
        }

        let handle = UIQADatalinkHandle(host: host)
        onFrameByHost[host] = onFrame

        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            self.handleOutboundFrame(host: host, seq: seq, frame: frame, onFrame: onFrame)
        }

        if let spec = specsByHost[host] {
            // Deliver initial frames asynchronously so manual "Connect" taps immediately populate telemetry.
            Task { @MainActor [weak self] in
                guard let self, !handle.isClosed else { return }
                self.deliverInitialFrames(for: spec)
                self.onConnectedHost?(host)
            }
        }
        return handle
    }

    func deliverInitialFrames(for spec: UIQABootstrap.CameraSpec) {
        guard let deliver = onFrameByHost[spec.host] else { return }
        let isRecording = recordingByHost[spec.host] ?? spec.recording
        let versionPayload = Array("dji\0\(spec.modelName)\0\(spec.firmware)\0".utf8)
        deliver(Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 1,
            flags: 0xC0,
            cmdSet: 0x00,
            cmdId: 0x00,
            payload: versionPayload
        ))
        deliver(Self.makeStatusFrame(
            recording: isRecording,
            elapsedSec: isRecording ? max(spec.elapsedSec, 1) : 0,
            totalMB: spec.totalStorageMB,
            freeMB: spec.freeStorageMB,
            remainingSec: spec.recordRemainingSec
        ))
        deliver(Self.makeBatteryFrame(
            percent: spec.batteryPercent,
            milliVolts: spec.batteryMilliVolts,
            isCharging: spec.isCharging
        ))
        if let zoomFactor = spec.zoomFactor {
            deliver(Self.makeLensZoomPush(zoomFactor: zoomFactor))
        }
    }

    private func handleOutboundFrame(
        host: String,
        seq: UInt16,
        frame: Duml.Frame,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) {
        guard let spec = specsByHost[host] else { return }

        // Start / Stop recording (0x02/0x02)
        if frame.cmdSet == 0x02, frame.cmdId == 0x02 {
            let wantRecording = (frame.payload == [0x01])
            recordingByHost[host] = wantRecording
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: 0x02,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: Duml.flagResponse,
                    cmdSet: 0x02,
                    cmdId: 0x02,
                    payload: [0x00]
                ))
                onFrame(Self.makeStatusFrame(
                    recording: wantRecording,
                    elapsedSec: wantRecording ? 1 : 0,
                    totalMB: spec.totalStorageMB,
                    freeMB: spec.freeStorageMB,
                    remainingSec: spec.recordRemainingSec
                ))
            }
            return
        }

        // Optical lens / live zoom (0x02/0xB8)
        if frame.cmdSet == 0x02, frame.cmdId == 0xB8 {
            let matchedFactor = Self.knownZoomFactors.first {
                Commands.setZoom(factor: $0).payload == frame.payload
            } ?? 1.0
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera,
                    receiver: Duml.senderApp,
                    seq: seq,
                    flags: 0xC0,
                    cmdSet: 0x02,
                    cmdId: 0xB8,
                    payload: [0x00]
                ))
                onFrame(Self.makeLensZoomPush(zoomFactor: matchedFactor))
            }
            return
        }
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

    private static func makeStatusFrame(
        recording: Bool,
        elapsedSec: Int,
        totalMB: UInt32,
        freeMB: UInt32,
        remainingSec: Int
    ) -> Duml.Frame {
        var payload = [UInt8](repeating: 0, count: 58)
        payload[0] = recording ? 0x81 : 0x01
        payload[5] = UInt8(totalMB & 0xFF)
        payload[6] = UInt8((totalMB >> 8) & 0xFF)
        payload[7] = UInt8((totalMB >> 16) & 0xFF)
        payload[8] = UInt8((totalMB >> 24) & 0xFF)
        payload[9] = UInt8(freeMB & 0xFF)
        payload[10] = UInt8((freeMB >> 8) & 0xFF)
        payload[11] = UInt8((freeMB >> 16) & 0xFF)
        payload[12] = UInt8((freeMB >> 24) & 0xFF)
        let rem = UInt32(max(0, remainingSec))
        payload[17] = UInt8(rem & 0xFF)
        payload[18] = UInt8((rem >> 8) & 0xFF)
        payload[19] = UInt8((rem >> 16) & 0xFF)
        payload[20] = UInt8((rem >> 24) & 0xFF)
        let el = UInt16(min(max(0, elapsedSec), Int(UInt16.max)))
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

    private static func makeBatteryFrame(
        percent: Int,
        milliVolts: Int,
        isCharging: Bool
    ) -> Duml.Frame {
        var payload = [UInt8](repeating: 0, count: 36)
        let mv = UInt16(min(max(0, milliVolts), Int(UInt16.max)))
        payload[1] = UInt8(mv & 0xFF)
        payload[2] = UInt8((mv >> 8) & 0xFF)
        payload[20] = UInt8(min(max(0, percent), 100))
        payload[32] = isCharging ? 1 : 0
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

    private static func makeLensZoomPush(zoomFactor: Double) -> Duml.Frame {
        let encoded = CamFov.lensPosition(for: zoomFactor)
        var value = [UInt8](repeating: 0, count: 16)
        value[14] = UInt8(encoded & 0xFF)
        value[15] = UInt8((encoded >> 8) & 0xFF)
        let payload = SubscribePush.pack(name: "cam_lens_state", value: value)
        return Duml.Frame(
            sender: Duml.rxCamera,
            receiver: Duml.senderApp,
            seq: 10,
            flags: 0x00,
            cmdSet: 0x00,
            cmdId: 0x99,
            payload: payload
        )
    }
}
#endif
