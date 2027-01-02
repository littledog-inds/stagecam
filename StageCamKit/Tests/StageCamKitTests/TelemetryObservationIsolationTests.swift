import CoreGraphics
import Foundation
import Observation
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(UIKit)
import UIKit
#endif
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class ObsTestDJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var metrics = DJIDatalinkMetrics()

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? { isClosed ? nil : 1 }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { metrics }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class ObsTestDJITransport: DJIStationTransport {
    var handlesByHost: [String: ObsTestDJIHandle] = [:]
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
        let handle = ObsTestDJIHandle(host: host)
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

@MainActor
private final class ObsTestPhoneTransport: PhoneCameraTransport {
    final class FakeHandle: PhoneCameraConnectionHandle {
        let resolvedHost: String
        let resolvedPort: UInt16
        var isClosed = false
        var onCommand: (@MainActor (PhoneCameraCommand) -> Void)?
        var onClosed: (@MainActor () -> Void)?

        init(host: String, port: UInt16) {
            self.resolvedHost = host
            self.resolvedPort = port
        }

        func send(_ data: Data) async throws {
            guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
            var decoder = PhoneCameraFrameDecoder()
            let frames = try decoder.append(data)
            for frame in frames {
                if case .controlJSON(let payload) = frame,
                   let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
                {
                    onCommand?(cmd)
                }
            }
        }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            onClosed?()
        }
    }

    let nodeID = UUID()
    let takeID = UUID()
    var handle: FakeHandle?
    var onData: (@MainActor (Data) -> Void)?

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}

    func makeStatus(recording: Bool, elapsedSeconds: Int?, batteryPercent: Int = 82) -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: "Stage iPhone",
            modelName: "iPhone17,1",
            osVersion: "26.0",
            isRecording: recording,
            recordingElapsedSeconds: elapsedSeconds,
            activeTakeID: recording ? takeID : nil,
            activeLens: .wide,
            availableLenses: [PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0)],
            resolution: .p4K,
            frameRate: 30,
            batteryPercent: batteryPercent,
            isCharging: false,
            storageFreeMB: 24_000,
            storageTotalMB: 128_000,
            recordRemainingSeconds: 3600,
            thermalState: .nominal,
            isPreviewStreaming: true,
            serverPort: PhoneCameraProtocol.defaultPort
        )
    }

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let h = FakeHandle(host: host, port: port)
        self.handle = h
        self.onData = onData
        h.onClosed = { onDisconnect(nil) }
        h.onCommand = { [weak self] cmd in
            guard let self else { return }
            if case .hello = cmd {
                let status = self.makeStatus(recording: true, elapsedSeconds: 10)
                if let wire = try? PhoneCameraFrameCodec.encodeEvent(
                    .welcome(protocolVersion: Int(PhoneCameraProtocol.protocolVersion), status: status)
                ) {
                    onData(wire)
                }
            }
        }
        return h
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.150", port: PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }
}

private final class MutableThermalLevelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var level: PreviewThermalLevel
    init(_ initial: PreviewThermalLevel) { self.level = initial }
    var current: PreviewThermalLevel {
        get { lock.withLock { level } }
        set { lock.withLock { level = newValue } }
    }
}

private final class ObsWarmDecoder: WarmVideoDecoding, @unchecked Sendable {
    var onDeliverOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onFirstOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onDecodeError: (@MainActor @Sendable (Int32) -> Void)?

    func setPresenting(_ active: Bool) {}
    func reset() {}
    func submit(_ parsed: LiveVideoFrameParser.ParsedAccessUnit) {
        let deliver = onDeliverOutput
        Task { @MainActor in
            deliver?(true)
        }
    }
}

private final class ObservationFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _fired = false
    var fired: Bool {
        get { lock.withLock { _fired } }
        set { lock.withLock { _fired = newValue } }
    }
}

private func makeRecording0280Frame(recording: Bool, elapsedSeconds: Int, seq: UInt16 = 1) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    // Remaining record seconds @17 (u32 LE) = 3600 s
    let remain: UInt32 = 3600
    payload[17] = UInt8(remain & 0xFF)
    payload[18] = UInt8((remain >> 8) & 0xFF)
    payload[19] = UInt8((remain >> 16) & 0xFF)
    payload[20] = UInt8((remain >> 24) & 0xFF)
    // Elapsed seconds @29 (u32 LE)
    let elapsed = UInt32(max(0, elapsedSeconds))
    payload[29] = UInt8(elapsed & 0xFF)
    payload[30] = UInt8((elapsed >> 8) & 0xFF)
    payload[31] = UInt8((elapsed >> 16) & 0xFF)
    payload[32] = UInt8((elapsed >> 24) & 0xFF)
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: seq,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

private func makePocketV2AudioFrame(left: UInt16, right: UInt16, seq: UInt16) -> Duml.Frame {
    var bytes = [UInt8](repeating: 0, count: 114)
    func putU16BE(_ offset: Int, _ value: UInt16) {
        bytes[offset] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 1] = UInt8(value & 0xFF)
    }
    putU16BE(2, left)
    putU16BE(4, 3)
    putU16BE(6, left)
    putU16BE(8, right)
    putU16BE(10, 100)
    putU16BE(12, 100)
    return Duml.Frame(
        sender: 0x02,
        receiver: Duml.senderApp,
        seq: seq,
        flags: 0x00,
        cmdSet: 0x00,
        cmdId: 0x99,
        payload: SubscribePush.pack(name: "cam_audio_status_v2", value: bytes)
    )
}

private func makeTinyDecodedImage() -> PhonePreviewDecodedImage? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    var pixel: [UInt8] = [0x20, 0x40, 0x60, 0xFF]
    guard let ctx = CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ), let cgImage = ctx.makeImage() else {
        return nil
    }
    #if canImport(UIKit)
    return PhonePreviewDecodedImage(cgImage: cgImage, uiImage: UIImage(cgImage: cgImage))
    #else
    return PhonePreviewDecodedImage(cgImage: cgImage)
    #endif
}

private func makeHEVCKeyframeAnnexB() -> [UInt8] {
    // Valid base-layer HEVC VPS (0x40 0x01), SPS (0x42 0x01), PPS (0x44 0x01), IDR_W_RADL (0x26 0x01)
    [
        0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01,
        0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01, 0x01,
        0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xC0, 0xF3,
        0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF, 0x01,
    ]
}

private func makeHEVCInterFrameAnnexB() -> [UInt8] {
    // Non-IRAP TRAIL_R slice (NAL type 1 -> (1 << 1) = 0x02)
    [0x00, 0x00, 0x00, 0x01, 0x02, 0x01, 0xAA, 0xBB]
}

// MARK: - Observation Isolation Test Suite (#173)

@Suite("A12 Telemetry, Timer, Audio Fast-Path, and Preview Observation Isolation (#173)")
@MainActor
struct TelemetryObservationIsolationTests {

    @Test("1 Hz elapsed-seconds-only tick notifies ONLY RecordingDurationLabel observers, not rosterStatus, root store, or sibling cards")
    func elapsedSecondsTickIsIsolatedFromRosterRootAndSiblings() async throws {
        let transport = ObsTestDJITransport()
        let camA = KitCamera(
            nickname: "Cam A",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0017,
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camB = KitCamera(
            nickname: "Cam B",
            role: "Tight",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.102",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [camA, camB])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            timing: DJIStationSession.TimingPolicy(keepaliveInterval: .seconds(60))
        )

        let sessionA = try #require(store.sessions[camA.id])
        let sessionB = try #require(store.sessions[camB.id])
        await sessionA.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        await sessionB.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)

        let deliverA = try #require(transport.onFrameByHost["192.168.8.101"])
        let deliverB = try #require(transport.onFrameByHost["192.168.8.102"])
        // Establish initial rolling state on Cam A and stopped state on Cam B.
        deliverA(makeRecording0280Frame(recording: true, elapsedSeconds: 10, seq: 1))
        deliverB(makeRecording0280Frame(recording: false, elapsedSeconds: 0, seq: 1))
        #expect(sessionA.presentation.recordingElapsedSeconds == 10)
        #expect(sessionA.presentation.rosterStatus.recordingPhase == .recording)

        let elapsedFlag = ObservationFlagBox()
        let rosterStatusFlag = ObservationFlagBox()
        let rootStoreFlag = ObservationFlagBox()
        let telemetryFlag = ObservationFlagBox()
        let siblingFlag = ObservationFlagBox()

        withObservationTracking {
            _ = sessionA.presentation.recordingElapsedSeconds
        } onChange: {
            elapsedFlag.fired = true
        }

        withObservationTracking {
            _ = sessionA.presentation.rosterStatus
        } onChange: {
            rosterStatusFlag.fired = true
        }

        withObservationTracking {
            _ = store.roster.controlsSessions
            _ = store.roster.woodstockSessions
            _ = store.groupEligibility
            _ = store.cameraAlertSnapshots
            _ = store.frameRateAudit
            _ = store.isAuditoriumDimActive
            _ = store.shouldKeepScreenAwake
        } onChange: {
            rootStoreFlag.fired = true
        }

        withObservationTracking {
            _ = sessionA.telemetry
        } onChange: {
            telemetryFlag.fired = true
        }

        withObservationTracking {
            _ = sessionB.presentation.rosterStatus
            _ = sessionB.presentation.recordingElapsedSeconds
            _ = sessionB.presentation.battery
            _ = sessionB.presentation.storage
            _ = sessionB.presentation.link
        } onChange: {
            siblingFlag.fired = true
        }

        // Tick 1 Hz elapsed seconds 5 times without changing recording phase, battery, or storage.
        for tick in 11...15 {
            deliverA(makeRecording0280Frame(recording: true, elapsedSeconds: tick, seq: UInt16(tick)))
        }

        #expect(elapsedFlag.fired == true)
        #expect(sessionA.presentation.recordingElapsedSeconds == 15)
        #expect(sessionA.telemetry.recording == .recording(elapsedSeconds: 15))
        #expect(rosterStatusFlag.fired == false)
        #expect(rootStoreFlag.fired == false)
        #expect(telemetryFlag.fired == false)
        #expect(siblingFlag.fired == false)
    }

    @Test("PhoneCameraSession 1 Hz elapsed-seconds tick notifies ONLY recordingElapsedSeconds and equality-guards unchanged status properties")
    func phoneElapsedSecondsAndStatusEqualityGuarding() async throws {
        let phoneTransport = ObsTestPhoneTransport()
        let cam = KitCamera(
            nickname: "Phone 1",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone17,1",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let store = StageControllerStore(
            transport: ObsTestDJITransport(),
            phoneTransport: phoneTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            phoneTiming: PhoneCameraSession.TimingPolicy(keepaliveInterval: .seconds(60))
        )
        let phone = try #require(store.phoneSessions[cam.id])
        await phone.connect(explicitHost: "192.168.8.150", explicitPort: PhoneCameraProtocol.defaultPort)
        #expect(phone.presentation.recordingElapsedSeconds == 10)

        let elapsedFlag = ObservationFlagBox()
        let statusPropsFlag = ObservationFlagBox()
        let rootStoreFlag = ObservationFlagBox()

        withObservationTracking {
            _ = phone.presentation.recordingElapsedSeconds
        } onChange: {
            elapsedFlag.fired = true
        }

        withObservationTracking {
            _ = phone.presentation.rosterStatus
            _ = phone.telemetry
            _ = phone.activeLens
            _ = phone.availableLenses
            _ = phone.thermalState
            _ = phone.resolution
            _ = phone.activeTakeID
            _ = phone.previewState
        } onChange: {
            statusPropsFlag.fired = true
        }

        withObservationTracking {
            _ = store.groupEligibility
            _ = store.cameraAlertSnapshots
            _ = store.frameRateAudit
            _ = store.isAuditoriumDimActive
        } onChange: {
            rootStoreFlag.fired = true
        }

        let onData = try #require(phoneTransport.onData)
        for sec in 11...14 {
            let status = phoneTransport.makeStatus(recording: true, elapsedSeconds: sec)
            let wire = try PhoneCameraFrameCodec.encodeEvent(.status(status))
            onData(wire)
        }

        #expect(elapsedFlag.fired == true)
        #expect(phone.presentation.recordingElapsedSeconds == 14)
        #expect(phone.telemetry.recording == .recording(elapsedSeconds: 14))
        #expect(statusPropsFlag.fired == false)
        #expect(rootStoreFlag.fired == false)
    }

    @Test("10-30 Hz DJI audio pushes take the fast-path without rebuilding controlState, running syncTelemetry, or recomputing zoom stops")
    func djiAudioFastPathSkipsControlStateAndZoomStopRecomputation() async throws {
        let transport = ObsTestDJITransport()
        let cam = KitCamera(
            nickname: "Pocket 3",
            role: "Center",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0017,
            lastKnownHost: "192.168.8.101"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: DJIStationSession.TimingPolicy(keepaliveInterval: .seconds(60))
        )
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        let deliver = try #require(transport.onFrameByHost["192.168.8.101"])

        // Prime initial status + first audio push so `hasAudioLevels` is already established.
        deliver(makeRecording0280Frame(recording: false, elapsedSeconds: 0, seq: 1))
        deliver(makePocketV2AudioFrame(left: 20, right: 20, seq: 2))
        _ = session.supportedZoomStops
        #expect(session.audioLevels != nil)

        let fastPathBefore = session.audioFastPathCount
        let controlSyncBefore = session.controlStateSyncCount
        let zoomComputeBefore = session.zoomStopsComputeCount
        let fullTelemetrySyncBefore = session.fullTelemetrySyncCount

        let audioFlag = ObservationFlagBox()
        let nonAudioFlag = ObservationFlagBox()

        withObservationTracking {
            _ = session.audioLevels
        } onChange: {
            audioFlag.fired = true
        }

        withObservationTracking {
            _ = session.presentation.rosterStatus
            _ = session.telemetry
            _ = session.controlState
            _ = session.supportedZoomStops
        } onChange: {
            nonAudioFlag.fired = true
        }

        // Burst 30 audio frames (simulating 30 Hz audio stream for 1 second).
        for idx in 0..<30 {
            let level = UInt16(15 + (idx * 3) % 70)
            deliver(makePocketV2AudioFrame(left: level, right: level, seq: UInt16(100 + idx)))
        }

        #expect(audioFlag.fired == true)
        #expect(session.audioFastPathCount == fastPathBefore + 30)
        #expect(session.controlStateSyncCount == controlSyncBefore)
        #expect(session.zoomStopsComputeCount == zoomComputeBefore)
        #expect(session.fullTelemetrySyncCount == fullTelemetrySyncBefore)
        #expect(nonAudioFlag.fired == false)

        // Repeated reads of `supportedZoomStops` with unchanged capture context hit the cache.
        _ = session.supportedZoomStops
        _ = session.supportedZoomStops
        #expect(session.zoomStopsComputeCount == zoomComputeBefore)
    }

    @Test("Throughput-only link updates notify ONLY presentation.link (CameraLinkStatusView) observers")
    func throughputOnlyLinkUpdatesAreIsolated() async throws {
        let transport = ObsTestDJITransport()
        let cam = KitCamera(
            nickname: "Action 6",
            role: "Stage Right",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.105"
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: DJIStationSession.TimingPolicy(keepaliveInterval: .seconds(60))
        )
        await session.connect(explicitHost: "192.168.8.105", allowBLEFallback: false)
        let deliver = try #require(transport.onFrameByHost["192.168.8.105"])
        deliver(makeRecording0280Frame(recording: true, elapsedSeconds: 30, seq: 1))

        let linkFlag = ObservationFlagBox()
        let otherPresentationFlag = ObservationFlagBox()

        withObservationTracking {
            _ = session.presentation.link
        } onChange: {
            linkFlag.fired = true
        }

        withObservationTracking {
            _ = session.presentation.rosterStatus
            _ = session.presentation.recordingElapsedSeconds
            _ = session.presentation.battery
            _ = session.presentation.storage
            _ = session.telemetry
        } onChange: {
            otherPresentationFlag.fired = true
        }

        // Drive the real production `sampleLinkMetrics` -> `linkMetrics.didSet` -> `presentation.updateLink` path.
        let handle = try #require(transport.handlesByHost["192.168.8.105"])
        handle.metrics = DJIDatalinkMetrics(
            receivedDatagrams: 145,
            receiveErrors: 0,
            lastDatagramAge: 0.1
        )
        session.sampleLinkMetricsNow()

        #expect(linkFlag.fired == true)
        #expect(session.presentation.link.metrics == session.linkMetrics)
        #expect(session.presentation.link.metrics.datagramsPerSecond > 0)
        #expect(otherPresentationFlag.fired == false)

        // Also verify battery/storage updates do NOT invalidate zoom stop observers (`supportedZoomStops`).
        let zoomFlag = ObservationFlagBox()
        withObservationTracking {
            _ = session.supportedZoomStops
        } onChange: {
            zoomFlag.fired = true
        }
        var battPayload = [UInt8](repeating: 0, count: 34)
        battPayload[20] = 64 // 64% battery
        deliver(
            Duml.Frame(
                sender: 0x0B,
                receiver: Duml.senderApp,
                seq: 20,
                flags: 0x00,
                cmdSet: 0x0D,
                cmdId: 0x02,
                payload: battPayload
            )
        )
        #expect(session.presentation.battery.percent == 64)
        #expect(zoomFlag.fired == false)
    }

    @Test("Phone JPEG frame ticks notify ONLY PhonePreviewSurface (previewPicture) and DJI frame counters produce zero observation churn")
    func phonePreviewAndDJIVideoFrameCounterIsolation() async throws {
        let decodedStub = try #require(makeTinyDecodedImage())
        let phoneTransport = ObsTestPhoneTransport()
        let cam = KitCamera(
            nickname: "Phone Preview",
            role: "Overhead",
            family: .iPhoneCamera,
            modelName: "iPhone17,1",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )
        let decoder = PhonePreviewJPEGDecoder(decodeTransform: { _ in decodedStub })
        let phone = PhoneCameraSession(
            camera: cam,
            transport: phoneTransport,
            timing: PhoneCameraSession.TimingPolicy(keepaliveInterval: .seconds(60)),
            previewDecoder: decoder
        )
        await phone.connect(explicitHost: "192.168.8.150", explicitPort: PhoneCameraProtocol.defaultPort)
        phone.setInlinePreviewEnabled(true)

        let onData = try #require(phoneTransport.onData)
        let jpegPayload = Data([0xFF, 0xD8, 0xFF, 0xD9])
        let firstPreviewWire = try PhoneCameraFrameCodec.encodePreview(
            PhonePreviewFrame(sequence: 1, width: 1, height: 1, codec: .jpeg, data: jpegPayload)
        )
        onData(firstPreviewWire)
        // Allow off-main decode delivery onto MainActor to prime `.streaming` + initial image.
        try await Task.sleep(for: .milliseconds(80))
        #expect(phone.previewState == .streaming)
        #expect(phone.previewPicture.frameRevision >= 1)

        let pictureFlag = ObservationFlagBox()
        let controlsFlag = ObservationFlagBox()

        withObservationTracking {
            _ = phone.previewPicture.frameRevision
            #if canImport(CoreGraphics)
            _ = phone.previewPicture.cgImage
            #endif
        } onChange: {
            pictureFlag.fired = true
        }

        withObservationTracking {
            _ = phone.presentation.rosterStatus
            _ = phone.presentation.recordingElapsedSeconds
            _ = phone.previewState
            _ = phone.activeLens
            _ = phone.telemetry
            _ = phone.isCommandInFlight
            _ = phone.previewFramesReceived
            _ = phone.previewFramesDecoded
            _ = phone.previewDecodesDropped
        } onChange: {
            controlsFlag.fired = true
        }

        for i in 1...5 {
            let nextWire = try PhoneCameraFrameCodec.encodePreview(
                PhonePreviewFrame(sequence: UInt32(i + 1), width: 1, height: 1, codec: .jpeg, data: jpegPayload)
            )
            onData(nextWire)
        }
        try await Task.sleep(for: .milliseconds(80))

        #expect(pictureFlag.fired == true)
        #expect(phone.previewFramesReceived >= 6)
        #expect(controlsFlag.fired == false)

        // Verify DJI LiveVideoStreamController frame counters are @ObservationIgnored and codecLabel/state are equality-guarded.
        let video = LiveVideoStreamController(warmDecoderFactory: { ObsWarmDecoder() })
        video.startWarmDecoding()
        video.setPresentationActive(true)
        let t0 = MonotonicInstant.now()
        _ = video.ingestAccessUnit(makeHEVCKeyframeAnnexB(), at: t0)
        try await Task.sleep(for: .milliseconds(30))
        #expect(video.codecLabel == "HEVC")
        #expect(video.state == .streaming)
        #expect(video.hasRenderedPicture == true)
        let initialEnqueued = video.enqueuedFrames
        let initialDecoded = video.decodedFrames
        #expect(initialEnqueued >= 1)
        #expect(initialDecoded >= 1)

        let videoObserverFlag = ObservationFlagBox()
        withObservationTracking {
            _ = video.state
            _ = video.codecLabel
            _ = video.hasRenderedPicture
            _ = video.hasWarmDecodedOutput
            _ = video.enqueuedFrames
            _ = video.decodedFrames
            _ = video.droppedFrames
            _ = video.lastFrameAt
        } onChange: {
            videoObserverFlag.fired = true
        }

        for step in 1...10 {
            _ = video.ingestAccessUnit(makeHEVCInterFrameAnnexB(), at: t0 + .milliseconds(step * 33))
        }
        try await Task.sleep(for: .milliseconds(50))

        #expect(video.enqueuedFrames == initialEnqueued + 10)
        #expect(video.decodedFrames == initialDecoded + 10)
        #expect(videoObserverFlag.fired == false)
    }

    @Test("Controller logs initial state and transitions but refreshes preview policy on every thermal notification")
    func singleThermalNotificationTriggersExactlyOnePolicyRefresh() async throws {
        let center = NotificationCenter()
        let thermalBox = MutableThermalLevelBox(.nominal)
        let cam = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0017,
            lastKnownHost: "192.168.8.101"
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let log = SessionLogStore(fileURL: url, hydrateFromDisk: false, mirrorToOSLog: false)
        let store = StageControllerStore(
            transport: ObsTestDJITransport(),
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            activityLog: log,
            notificationCenter: center,
            thermalLevelProvider: { thermalBox.current }
        )

        #expect(store.thermalLevel == .nominal)
        let initial = log.currentEntries().filter { $0.rawCategory == "thermal" }
        #expect(initial.map(\.message) == ["controller initial=nominal"])
        let refreshesBefore = store.thermalPolicyRefreshCount
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        #expect(store.thermalPolicyRefreshCount == refreshesBefore + 1)

        thermalBox.current = .serious
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)

        #expect(store.thermalLevel == .serious)
        #expect(store.thermalPolicyRefreshCount == refreshesBefore + 2)
        thermalBox.current = .critical
        store.setWoodstockPreviewActive(true)
        #expect(store.thermalLevel == .critical)
        #expect(store.thermalPolicyRefreshCount == refreshesBefore + 3)
        let session = try #require(store.sessions[cam.id])
        #expect(!session.liveVideo.policy.decodeEnabled)
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        thermalBox.current = .nominal
        center.post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        #expect(session.liveVideo.policy.decodeEnabled)

        let text = await log.sanitizedExportTextAsync()
        let entries = text.components(separatedBy: "\n").filter { $0.contains("[thermal]") }
        let messages = entries.map { $0.components(separatedBy: "[INFO] ").last ?? "" }
        #expect(messages == [
            "controller initial=nominal",
            "controller previous=nominal current=serious",
            "controller previous=serious current=critical",
            "controller previous=critical current=nominal"
        ])
    }

    @Test("CameraRoster rebuilds ONLY on kit membership, identity, or pane-order changes")
    func cameraRosterRebuildsOnlyOnStructuralChanges() async throws {
        let transport = ObsTestDJITransport()
        let cam1 = KitCamera(
            nickname: "Cam 1",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0017,
            lastKnownHost: "192.168.8.101"
        )
        let cam2 = KitCamera(
            nickname: "Cam 2",
            role: "Tight",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            lastKnownHost: "192.168.8.102"
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(cameras: [cam1, cam2])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            timing: DJIStationSession.TimingPolicy(keepaliveInterval: .seconds(60))
        )

        let baselineRebuilds = store.roster.rebuildCount
        let controlsFlag = ObservationFlagBox()
        let woodstockFlag = ObservationFlagBox()

        withObservationTracking {
            _ = store.roster.controlsSessions
        } onChange: {
            controlsFlag.fired = true
        }
        withObservationTracking {
            _ = store.roster.woodstockSessions
        } onChange: {
            woodstockFlag.fired = true
        }

        // Non-structural changes: preferences, metadata update (same ID/session), and live telemetry ticks.
        _ = store.updatePreferences { $0.auditoriumDimModeEnabled.toggle() }
        _ = store.updateCamera(
            cam1.id,
            nickname: "Center Wide",
            role: cam1.role,
            host: cam1.lastKnownHost
        )
        let session1 = try #require(store.sessions[cam1.id])
        await session1.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        let deliver1 = try #require(transport.onFrameByHost["192.168.8.101"])
        deliver1(makeRecording0280Frame(recording: true, elapsedSeconds: 5, seq: 1))
        deliver1(makeRecording0280Frame(recording: true, elapsedSeconds: 6, seq: 2))

        #expect(controlsFlag.fired == false)
        #expect(woodstockFlag.fired == false)
        #expect(store.roster.rebuildCount == baselineRebuilds)

        // Pane-order change: rebuilds woodstockSessions ONLY (controlsSessions order unchanged).
        let swapped = store.swapWoodstockPanes(cam1.id, with: cam2.id)
        #expect(swapped == true)
        #expect(woodstockFlag.fired == true)
        #expect(controlsFlag.fired == false)
        #expect(store.roster.rebuildCount == baselineRebuilds + 1)

        // Membership change: adding a 3rd camera rebuilds both controlsSessions and woodstockSessions.
        let controlsAfterAdd = ObservationFlagBox()
        let woodstockAfterAdd = ObservationFlagBox()
        withObservationTracking {
            _ = store.roster.controlsSessions
        } onChange: {
            controlsAfterAdd.fired = true
        }
        withObservationTracking {
            _ = store.roster.woodstockSessions
        } onChange: {
            woodstockAfterAdd.fired = true
        }

        let outcome = await store.addCameraByManualIP(
            host: "192.168.8.103",
            nickname: "Cam 3",
            role: "Stage Left",
            modelName: "Osmo Nano"
        )
        #expect(outcome != nil)
        #expect(controlsAfterAdd.fired == true)
        #expect(woodstockAfterAdd.fired == true)
        #expect(store.roster.rebuildCount == baselineRebuilds + 2)
        #expect(store.roster.controlsSessions.count == 3)
        #expect(store.roster.woodstockSessions.count == 3)
    }
}
