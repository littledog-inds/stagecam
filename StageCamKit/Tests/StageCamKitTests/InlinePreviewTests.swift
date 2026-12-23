import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Local Deterministic Fakes

@MainActor
private final class InlineDJITestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [(seq: UInt16, frame: Duml.Frame)] = []
    var startLiveViewCount = 0
    var recoverStalledCount = 0
    var stopLiveViewCount = 0
    var onAccessUnit: (@MainActor ([UInt8]) -> Void)?
    var onDiscontinuity: (@MainActor () -> Void)?
    private var nextSeq: UInt16 = 0xC000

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
private final class InlineDJITestTransport: DJIStationTransport {
    var handlesByHost: [String: InlineDJITestHandle] = [:]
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
        let handle = InlineDJITestHandle(host: host)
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
private final class InlinePhoneBackend: PhoneCameraNodeBackend {
    let nodeID = UUID()
    var deviceName = "Stage iPhone"
    var modelName = "iPhone18,2"
    var osVersion = "iOS 26.0"
    var isRecording = false
    var isRecordingTransitionInFlight = false
    var recordingElapsedSeconds: Int = 0
    var activeTakeID: UUID?
    var activeLens: PhoneCameraLens = .wide
    var availableLenses: [PhoneLensDescriptor] = [
        PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.5x", zoomFactor: 0.5),
        PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0),
    ]
    var isPreviewStreaming = false
    var previewStartCalls = 0
    var previewStopCalls = 0
    var lastPreviewMaxFPS: Int = 0
    var startRecordingCalls = 0
    var stopRecordingCalls = 0

    func currentStatus(serverPort: UInt16) -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: deviceName,
            modelName: modelName,
            osVersion: osVersion,
            isRecording: isRecording,
            recordingElapsedSeconds: isRecording ? recordingElapsedSeconds : nil,
            activeTakeID: activeTakeID,
            activeLens: activeLens,
            availableLenses: availableLenses,
            resolution: .p4K,
            frameRate: 30,
            movieFragmentIntervalSeconds: 2.0,
            batteryPercent: 88,
            isCharging: true,
            storageFreeMB: 64_000,
            storageTotalMB: 128_000,
            recordRemainingSeconds: 3600,
            thermalState: .nominal,
            timecode: "20:00:00:00",
            audioLeftDBFS: -16.0,
            audioRightDBFS: -16.0,
            isPreviewStreaming: isPreviewStreaming,
            serverPort: serverPort
        )
    }

    func startRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        startRecordingCalls += 1
        isRecording = true
        recordingElapsedSeconds = 5
        activeTakeID = UUID()
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func stopRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        stopRecordingCalls += 1
        isRecording = false
        recordingElapsedSeconds = 0
        activeTakeID = nil
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func selectLens(_ lens: PhoneCameraLens) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        activeLens = lens
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setFormat(resolution: PresetResolution, frameRate: Int) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setPreviewStreaming(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) {
        isPreviewStreaming = enabled
        if enabled {
            previewStartCalls += 1
            lastPreviewMaxFPS = maxFPS
        } else {
            previewStopCalls += 1
        }
    }
}

@MainActor
private final class InlineServerClientHandle: PhoneCameraServerClientHandle {
    let clientID = UUID()
    let remoteDescription = "192.168.8.175:51234"
    var isClosed = false
    var onDeliverToController: ((Data) -> Void)?
    var onControllerClosed: (() -> Void)?

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        onDeliverToController?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onControllerClosed?()
    }
}

@MainActor
private final class InlineControllerConnectionHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    var isClosed = false
    var onDeliverToServer: ((Data) -> Void)?
    var onServerClosed: (() -> Void)?

    init(host: String, port: UInt16) {
        self.resolvedHost = host
        self.resolvedPort = port
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        onDeliverToServer?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onServerClosed?()
    }
}

@MainActor
private final class InlinePhoneLANBridge: PhoneCameraTransport, PhoneCameraServerTransport {
    var listeningPort: UInt16?
    private var onServerClientConnected: (
        @MainActor (
            any PhoneCameraServerClientHandle,
            @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
        ) -> Void
    )?

    func startListening(
        preferredPort: UInt16?,
        bonjourServiceName: String,
        txtRecord: [String: String],
        onStateChange: @escaping @MainActor (PhoneCameraListenerState) -> Void,
        onClientConnected: @escaping @MainActor (
            any PhoneCameraServerClientHandle,
            @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
        ) -> Void
    ) throws -> UInt16 {
        let port = preferredPort ?? PhoneCameraProtocol.defaultPort
        listeningPort = port
        onServerClientConnected = onClientConnected
        onStateChange(.ready(port: port))
        return port
    }

    func stopListening() {
        listeningPort = nil
        onServerClientConnected = nil
    }

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        guard let onServerClientConnected else {
            throw PhoneCameraTransportError.connectionFailed("No server listening")
        }
        let serverSide = InlineServerClientHandle()
        let clientSide = InlineControllerConnectionHandle(host: host, port: port)
        var serverOnData: (@MainActor (Data) -> Void)?
        var serverOnClose: (@MainActor () -> Void)?

        onServerClientConnected(serverSide) { dataHandler, closeHandler in
            serverOnData = dataHandler
            serverOnClose = closeHandler
        }

        serverSide.onDeliverToController = { data in
            Task { @MainActor in onData(data) }
        }
        serverSide.onControllerClosed = {
            Task { @MainActor in onDisconnect("Server closed") }
        }
        clientSide.onDeliverToServer = { data in
            Task { @MainActor in serverOnData?(data) }
        }
        clientSide.onServerClosed = {
            Task { @MainActor in serverOnClose?() }
        }
        return clientSide
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(
            host: "192.168.8.150",
            port: listeningPort ?? PhoneCameraProtocol.defaultPort,
            onData: onData,
            onDisconnect: onDisconnect
        )
    }
}

private func makeInlineDJIStatusFrame(recording: Bool, shootingMode: UInt8 = 0x01) -> Duml.Frame {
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

private final class FailingShowKitStore: ShowKitPersistence, @unchecked Sendable {
    struct SaveFailure: Error {}
    private let lock = NSLock()
    private var stored: ShowKit
    var failSaves: Bool {
        get { lock.withLock { _failSaves } }
        set { lock.withLock { _failSaves = newValue } }
    }
    private var _failSaves = false

    init(initial: ShowKit) {
        self.stored = initial
    }

    func load() throws -> ShowKit {
        lock.withLock { stored }
    }

    func save(_ kit: ShowKit) throws {
        try lock.withLock {
            if _failSaves { throw SaveFailure() }
            stored = kit
        }
    }
}

@MainActor
private func waitUntilCondition(timeoutMs: Int = 1000, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
    while !condition() && ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
private func hasStopRecordingFrame(_ handle: InlineDJITestHandle) -> Bool {
    for sent in handle.sentFrames {
        if sent.frame.cmdSet == 0x02 && sent.frame.cmdId == 0x02 && sent.frame.payload == [0x00] {
            return true
        }
    }
    return false
}

// MARK: - Tests

@Suite("Issue #52: Inline Per-Camera Live Preview")
struct InlinePreviewTests {

    @Test("Default-off state protects iPad headroom and rejects non-preview-capable cameras")
    @MainActor
    func defaultOffAndUnsupportedCameraRejection() {
        let djiCam = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let phoneCam = KitCamera(nickname: "Stage iPhone", family: .iPhoneCamera, modelName: "iPhone 18 Pro", lastKnownHost: "192.168.8.150", lastKnownPort: PhoneCameraProtocol.defaultPort)
        let zoomCam = KitCamera(nickname: "Zoom H4", family: .zoomBTA1, modelName: "Zoom H4essential")
        let instaBLE = KitCamera(nickname: "GO 3S", family: .insta360Bluetooth, modelName: "Insta360 GO 3S")
        let instaGPS = KitCamera(nickname: "X5 Remote", family: .insta360GPSRemote, modelName: "Insta360 X5")
        let instaLuna = KitCamera(nickname: "Luna", family: .insta360Luna, modelName: "Insta360 Luna")
        let djiBLE = KitCamera(nickname: "DJI BLE", family: .djiBluetooth, modelName: "Osmo Action 6")

        let bridge = InlinePhoneLANBridge()
        let store = StageControllerStore(
            transport: InlineDJITestTransport(),
            phoneTransport: bridge,
            persistence: InMemoryShowKitStore(
                initial: ShowKit(
                    showNetworkSSID: "SHOW",
                    cameras: [djiCam, phoneCam, zoomCam, instaBLE, instaGPS, instaLuna, djiBLE]
                )
            ),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(keepaliveInterval: .zero)
        )

        // Default OFF for all cameras.
        #expect(store.inlinePreviewEnabledIDs.isEmpty)
        #expect(store.expandedInlinePreviewCameraID == nil)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == false)
        #expect(store.isInlinePreviewEnabled(for: phoneCam.id) == false)
        #expect(store.kit.preferences.rememberInlinePreviewPerCamera == false)

        // Preview-capable vs non-preview-capable gating.
        #expect(store.isInlinePreviewSupported(for: djiCam.id) == true)
        #expect(store.isInlinePreviewSupported(for: phoneCam.id) == true)
        #expect(store.isInlinePreviewSupported(for: zoomCam.id) == false)
        #expect(store.isInlinePreviewSupported(for: instaBLE.id) == false)
        #expect(store.isInlinePreviewSupported(for: instaGPS.id) == false)
        #expect(store.isInlinePreviewSupported(for: instaLuna.id) == false)
        #expect(store.isInlinePreviewSupported(for: djiBLE.id) == false)

        // Enabling or expanding non-preview cameras is cleanly rejected.
        #expect(store.setInlinePreviewEnabled(true, for: zoomCam.id) == false)
        #expect(store.toggleInlinePreview(for: instaBLE.id) == false)
        store.setExpandedInlinePreviewCamera(zoomCam.id)
        #expect(store.inlinePreviewEnabledIDs.isEmpty)
        #expect(store.expandedInlinePreviewCameraID == nil)

        let zoomDecision = store.inlinePreviewDecision(for: zoomCam.id)
        #expect(zoomDecision.isSupported == false)
        #expect(zoomDecision.isDecodingAllowed == false)
    }

    @Test("Per-camera inline preview toggle works independently for DJI and iPhone Camera Nodes")
    @MainActor
    func perCameraToggleDJIAndPhoneNodes() async {
        let djiTransport = InlineDJITestTransport()
        let phoneBridge = InlinePhoneLANBridge()
        let phoneBackend = InlinePhoneBackend()
        let server = PhoneCameraServer(transport: phoneBridge, backend: phoneBackend, telemetryInterval: .zero)
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let djiCam = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let phoneCam = KitCamera(nickname: "Stage iPhone", family: .iPhoneCamera, modelName: "iPhone 18 Pro", lastKnownHost: "192.168.8.150", lastKnownPort: PhoneCameraProtocol.defaultPort)

        let store = StageControllerStore(
            transport: djiTransport,
            phoneTransport: phoneBridge,
            persistence: InMemoryShowKitStore(
                initial: ShowKit(
                    showNetworkSSID: "SHOW",
                    cameras: [djiCam, phoneCam],
                    preferences: ControllerPreferences(autoShowInlinePreviewOnConnect: false)
                )
            ),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(keepaliveInterval: .zero)
        )
        store.applyThermalLevel(.nominal)

        await store.connectCamera(djiCam.id)
        await store.connectCamera(phoneCam.id)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeInlineDJIStatusFrame(recording: false))

        let djiSession = store.sessions[djiCam.id]!
        let phoneSession = store.phoneSessions[phoneCam.id]!
        let djiHandle = djiTransport.handlesByHost["192.168.8.101"]!

        // Both start OFF after connecting (zero unsolicited preview streams).
        #expect(djiHandle.startLiveViewCount == 0)
        #expect(phoneBackend.previewStartCalls == 0)
        #expect(djiSession.isInlinePreviewEnabled == false)
        #expect(phoneSession.isInlinePreviewEnabled == false)

        // Toggle DJI inline preview ON -> only DJI starts live view.
        #expect(store.toggleInlinePreview(for: djiCam.id) == true)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == true)
        #expect(djiSession.isInlinePreviewEnabled == true)
        #expect(djiHandle.startLiveViewCount == 1)
        #expect(djiSession.liveVideo.state == .waitingForKeyframe)
        #expect(phoneBackend.previewStartCalls == 0)

        // Toggle Phone inline preview ON -> Phone streams LAN JPEG frames.
        #expect(store.toggleInlinePreview(for: phoneCam.id) == true)
        #expect(await waitUntilCondition { phoneBackend.isPreviewStreaming })
        #expect(phoneBackend.isPreviewStreaming == true)
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22, 0xFF, 0xD9])
        server.broadcastPreviewFrame(PhonePreviewFrame(sequence: 1, width: 640, height: 360, codec: .jpeg, data: jpeg))
        #expect(await waitUntilCondition { phoneSession.previewState == .streaming })
        #expect(phoneSession.latestPreviewJPEG == jpeg)

        // Toggle DJI OFF -> detaches UI presentation cleanly without sending wire stop or resetting
        // camera stream activation; Phone keeps streaming.
        #expect(store.toggleInlinePreview(for: djiCam.id) == true)
        #expect(djiHandle.stopLiveViewCount == 0)
        #expect(djiSession.liveVideo.state == .idle)
        #expect(phoneSession.previewState == .streaming)

        // Toggling DJI back ON re-attaches presentation without resending redundant `09/A8` (GOP safe).
        #expect(store.toggleInlinePreview(for: djiCam.id) == true)
        #expect(djiHandle.startLiveViewCount == 1)
        #expect(djiSession.liveVideo.state == .waitingForKeyframe)
        #expect(store.toggleInlinePreview(for: djiCam.id) == true)
        #expect(djiSession.liveVideo.state == .idle)

        // Toggle Phone OFF -> Phone stops streaming cleanly.
        #expect(store.toggleInlinePreview(for: phoneCam.id) == true)
        #expect(await waitUntilCondition { !phoneBackend.isPreviewStreaming })
        #expect(phoneSession.previewState == .idle)
        #expect(phoneSession.latestPreviewJPEG == nil)

        store.disconnectCamera(djiCam.id)
        store.disconnectCamera(phoneCam.id)
        server.stop()
    }

    @Test("PreviewThermalPolicy enforces nominal, fair, serious caps/throttling, critical pause, and recovery")
    @MainActor
    func thermalPolicyEnforcementAndRecovery() async {
        let djiTransport = InlineDJITestTransport()
        let cam1 = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let cam2 = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.102")
        let cam3 = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.103")
        let camPocket3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.104")

        let store = StageControllerStore(
            transport: djiTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam1, cam2, cam3, camPocket3])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        store.applyThermalLevel(.nominal)

        for cam in [cam1, cam2, cam3, camPocket3] {
            await store.connectCamera(cam.id)
        }
        djiTransport.onFrameByHost["192.168.8.101"]?(makeInlineDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.102"]?(makeInlineDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.103"]?(makeInlineDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.104"]?(makeInlineDJIStatusFrame(recording: false))

        let s1 = store.sessions[cam1.id]!
        let s2 = store.sessions[cam2.id]!
        let s3 = store.sessions[cam3.id]!
        let sPocket3 = store.sessions[camPocket3.id]!

        // Enable cam1, cam2, cam3 inline previews (leave Pocket 3 inline OFF).
        store.setInlinePreviewEnabled(true, for: cam1.id)
        store.setInlinePreviewEnabled(true, for: cam2.id)
        store.setInlinePreviewEnabled(true, for: cam3.id)

        // Nominal & Fair: all 3 decode at full rate with no thermal badge.
        for level in [PreviewThermalLevel.nominal, PreviewThermalLevel.fair] {
            store.applyThermalLevel(level)
            #expect(store.inlinePreviewDecision(for: cam1.id).panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
            #expect(store.inlinePreviewDecision(for: cam2.id).panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
            #expect(store.inlinePreviewDecision(for: cam3.id).panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
            #expect(store.inlinePreviewDecision(for: cam3.id).thermalBadge == .none)
        }

        // Serious: max 2 active — slot 0 (cam1) full rate, slot 1 (cam2) keyframe-only throttled,
        // slot 2 (cam3) paused for thermal cap, and hidden Pocket 3 warm VT stays enabled!
        store.applyThermalLevel(.serious)
        let d1Serious = store.inlinePreviewDecision(for: cam1.id)
        let d2Serious = store.inlinePreviewDecision(for: cam2.id)
        let d3Serious = store.inlinePreviewDecision(for: cam3.id)
        #expect(d1Serious.panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        #expect(d1Serious.thermalBadge == .none)
        #expect(d2Serious.panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: true))
        #expect(d2Serious.thermalBadge == .throttled)
        #expect(d3Serious.panePolicy.decodeEnabled == false)
        #expect(d3Serious.thermalBadge == .pausedForThermal)
        #expect(s3.liveVideo.state == .pausedForThermal)
        #expect(sPocket3.liveVideo.policy.decodeEnabled == true)
        #expect(sPocket3.liveVideo.isWarmDecodingActive == true)

        // Expanding cam3 under .serious promotes cam3 to slot 0 (full rate) while cam2 is paused by cap!
        store.setExpandedInlinePreviewCamera(cam3.id)
        #expect(store.inlinePreviewDecision(for: cam3.id).panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        #expect(store.inlinePreviewDecision(for: cam3.id).thermalBadge == .none)
        #expect(store.inlinePreviewDecision(for: cam1.id).panePolicy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: true))
        #expect(store.inlinePreviewDecision(for: cam2.id).thermalBadge == .pausedForThermal)
        store.setExpandedInlinePreviewCamera(nil)

        // Critical: pauses ALL previews cleanly (including Pocket 3 warm VT) without disconnecting.
        store.applyThermalLevel(.critical)
        #expect(s1.liveVideo.state == .pausedForThermal)
        #expect(s2.liveVideo.state == .pausedForThermal)
        #expect(s3.liveVideo.state == .pausedForThermal)
        #expect(sPocket3.liveVideo.policy.decodeEnabled == false)
        #expect(store.inlinePreviewDecision(for: cam1.id).thermalBadge == .pausedForThermal)
        #expect(s1.linkStatus.isConnected)

        // Recovery back to .nominal resumes decode cleanly for all enabled inline cameras.
        store.applyThermalLevel(.nominal)
        #expect(s1.liveVideo.policy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        #expect(s2.liveVideo.policy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        #expect(s3.liveVideo.policy == PreviewPanePolicy(decodeEnabled: true, keyframeOnly: false))
        #expect(s1.liveVideo.state == .waitingForKeyframe)
        #expect(s3.liveVideo.state == .waitingForKeyframe)

        for cam in [cam1, cam2, cam3, camPocket3] {
            store.disconnectCamera(cam.id)
        }
    }

    @Test("Remembered inline preview persists opt-in and never auto-restores under elevated thermal state")
    @MainActor
    func rememberedInlinePreviewSafeReconnectGuard() async throws {
        // Verify backward-compatible decoding of legacy ShowKit JSON without new inline preview keys.
        let legacyJSON = #"{"showNetworkSSID":"SHOW","cameras":[{"id":"11111111-1111-4111-8111-111111111111","nickname":"Cam A","family":"djiStation","modelName":"Osmo Pocket 4 Pro"}]}"#
        let decodedLegacy = try JSONDecoder().decode(ShowKit.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.preferences.rememberInlinePreviewPerCamera == false)
        #expect(decodedLegacy.cameras.first?.inlinePreviewPreferred == false)

        let djiTransport = InlineDJITestTransport()
        let cam = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let persistence = InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))
        let store = StageControllerStore(
            transport: djiTransport,
            persistence: persistence,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        store.applyThermalLevel(.nominal)

        await store.connectCamera(cam.id)
        #expect(store.setRememberInlinePreviewPerCamera(true) == true)
        #expect(store.setInlinePreviewEnabled(true, for: cam.id) == true)
        #expect(store.kit.cameras.first?.inlinePreviewPreferred == true)

        // Disconnect clears active inline preview state.
        store.disconnectCamera(cam.id)
        #expect(store.isInlinePreviewEnabled(for: cam.id) == false)

        // Reconnecting under .serious thermal pressure MUST NOT auto-blast inline preview!
        store.applyThermalLevel(.serious)
        await store.connectCamera(cam.id)
        #expect(store.isInlinePreviewEnabled(for: cam.id) == false)
        #expect(djiTransport.handlesByHost["192.168.8.101"]?.startLiveViewCount == 0)

        // Disconnect and reconnect under .nominal thermal headroom safely restores remembered preview;
        // `09/A8` waits until fresh `0x02/0x80` confirms the camera is stopped (never sent while unknown).
        store.disconnectCamera(cam.id)
        store.applyThermalLevel(.nominal)
        await store.connectCamera(cam.id)
        #expect(store.isInlinePreviewEnabled(for: cam.id) == true)
        #expect(djiTransport.handlesByHost["192.168.8.101"]?.startLiveViewCount == 0)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeInlineDJIStatusFrame(recording: false))
        #expect(djiTransport.handlesByHost["192.168.8.101"]?.startLiveViewCount == 1)

        // Disabling remembrance clears stored per-camera preference.
        #expect(store.setRememberInlinePreviewPerCamera(false) == true)
        #expect(store.kit.cameras.first?.inlinePreviewPreferred == false)

        store.disconnectCamera(cam.id)
    }

    @Test("Issue #145: Auto-show inline preview on connect defaults ON under healthy thermal headroom, respects manual hide, and gates elevated thermal")
    @MainActor
    func autoShowInlinePreviewOnConnectDefaultsAndGuards() async throws {
        // Legacy ShowKit JSON decodes with autoShowInlinePreviewOnConnect == true and default visibility.
        let legacyJSON = #"{"showNetworkSSID":"SHOW","cameras":[{"id":"11111111-1111-4111-8111-111111111111","nickname":"Cam A","family":"djiStation","modelName":"Osmo Pocket 4 Pro"}]}"#
        let decodedLegacy = try JSONDecoder().decode(ShowKit.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.preferences.autoShowInlinePreviewOnConnect == true)
        #expect(decodedLegacy.preferences.cardTelemetryVisibility == .default)
        #expect(decodedLegacy.preferences.cardTelemetryVisibility.defaultInfoExpanded == false)
        #expect(decodedLegacy.preferences.cardTelemetryVisibility.showWiFiPerformance == true)
        #expect(decodedLegacy.preferences.cardTelemetryVisibility.showIPAddress == true)
        #expect(decodedLegacy.preferences.cardTelemetryVisibility.showAudioLevels == true)

        // Codable round-trip for custom CameraCardTelemetryVisibility & minimal/all presets.
        var customPrefs = ControllerPreferences(
            autoShowInlinePreviewOnConnect: false,
            cardTelemetryVisibility: .minimal
        )
        customPrefs.cardTelemetryVisibility.showAudioLevels = true
        customPrefs.cardTelemetryVisibility.defaultInfoExpanded = true
        let encoded = try JSONEncoder().encode(customPrefs)
        let decoded = try JSONDecoder().decode(ControllerPreferences.self, from: encoded)
        #expect(decoded.autoShowInlinePreviewOnConnect == false)
        #expect(decoded.cardTelemetryVisibility.showRecordingBanner == true)
        #expect(decoded.cardTelemetryVisibility.showBatteryAndStorage == true)
        #expect(decoded.cardTelemetryVisibility.showWiFiPerformance == false)
        #expect(decoded.cardTelemetryVisibility.showIPAddress == false)
        #expect(decoded.cardTelemetryVisibility.showAudioLevels == true)
        #expect(decoded.cardTelemetryVisibility.defaultInfoExpanded == true)

        let djiTransport = InlineDJITestTransport()
        let phoneBridge = InlinePhoneLANBridge()
        let phoneBackend = InlinePhoneBackend()
        let server = PhoneCameraServer(transport: phoneBridge, backend: phoneBackend, telemetryInterval: .zero)
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let djiCam = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let phoneCam = KitCamera(nickname: "Stage iPhone", family: .iPhoneCamera, modelName: "iPhone 18 Pro", lastKnownHost: "192.168.8.150", lastKnownPort: PhoneCameraProtocol.defaultPort)

        let store = StageControllerStore(
            transport: djiTransport,
            phoneTransport: phoneBridge,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [djiCam, phoneCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(keepaliveInterval: .zero)
        )
        store.applyThermalLevel(.nominal)

        // Connecting under .nominal automatically enables inline preview for both DJI & Phone nodes.
        await store.connectCamera(djiCam.id)
        await store.connectCamera(phoneCam.id)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == true)
        #expect(store.isInlinePreviewEnabled(for: phoneCam.id) == true)
        #expect(store.sessions[djiCam.id]?.isInlinePreviewEnabled == true)
        #expect(store.phoneSessions[phoneCam.id]?.isInlinePreviewEnabled == true)

        // Manually hiding preview during the session is respected on subsequent restore calls.
        #expect(store.setInlinePreviewEnabled(false, for: djiCam.id) == true)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == false)
        store.restoreRememberedInlinePreviewsIfSafe(for: djiCam.id)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == false)

        // Explicit disconnect + reconnect under .serious MUST NOT auto-blast inline preview.
        store.disconnectCamera(djiCam.id)
        store.applyThermalLevel(.serious)
        await store.connectCamera(djiCam.id)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == false)

        // Explicit disconnect + reconnect under .nominal re-enables preview automatically.
        store.disconnectCamera(djiCam.id)
        store.applyThermalLevel(.nominal)
        await store.connectCamera(djiCam.id)
        #expect(store.isInlinePreviewEnabled(for: djiCam.id) == true)

        // With rememberInlinePreviewPerCamera enabled, a newly added camera (override == nil)
        // still auto-shows preview on first connect instead of treating unset as dismissed.
        #expect(store.setRememberInlinePreviewPerCamera(true) == true)
        let addedOutcome = await store.addCameraByManualIP(
            host: "192.168.8.108",
            nickname: "Action 6",
            role: "Stage Left",
            modelName: "Osmo Action 6"
        )
        let newCamID = try #require(addedOutcome?.camera.id)
        #expect(store.isInlinePreviewEnabled(for: newCamID) == true)
        // Explicitly hiding it persists `false` override and keeps it off on reconnect.
        #expect(store.setInlinePreviewEnabled(false, for: newCamID) == true)
        #expect(store.kit.cameras.first(where: { $0.id == newCamID })?.inlinePreviewPreferenceOverride == false)
        store.disconnectCamera(newCamID)
        await store.connectCamera(newCamID)
        #expect(store.isInlinePreviewEnabled(for: newCamID) == false)

        store.disconnectCamera(newCamID)
        store.disconnectCamera(djiCam.id)
        store.disconnectCamera(phoneCam.id)
        server.stop()
    }

    @Test("Woodstock handoff avoids duplicate decoder starts and preserves inline preview and warm Pocket 3 decode")
    @MainActor
    func woodstockHandoffNoDuplicateStreamsOrWarmVTDrop() async {
        let djiTransport = InlineDJITestTransport()
        let phoneBridge = InlinePhoneLANBridge()
        let phoneBackend = InlinePhoneBackend()
        let server = PhoneCameraServer(transport: phoneBridge, backend: phoneBackend, telemetryInterval: .zero)
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let camP4 = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let camP3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.102")
        let camAction = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.103")
        let camPhone = KitCamera(nickname: "Stage iPhone", family: .iPhoneCamera, modelName: "iPhone 18 Pro", lastKnownHost: "192.168.8.150", lastKnownPort: PhoneCameraProtocol.defaultPort)

        let store = StageControllerStore(
            transport: djiTransport,
            phoneTransport: phoneBridge,
            persistence: InMemoryShowKitStore(
                initial: ShowKit(
                    showNetworkSSID: "SHOW",
                    cameras: [camP4, camP3, camAction, camPhone],
                    preferences: ControllerPreferences(autoShowInlinePreviewOnConnect: false)
                )
            ),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(keepaliveInterval: .zero)
        )
        store.applyThermalLevel(.nominal)

        for cam in [camP4, camP3, camAction, camPhone] {
            await store.connectCamera(cam.id)
        }
        djiTransport.onFrameByHost["192.168.8.101"]?(makeInlineDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.102"]?(makeInlineDJIStatusFrame(recording: true))
        djiTransport.onFrameByHost["192.168.8.103"]?(makeInlineDJIStatusFrame(recording: false))

        let p4Handle = djiTransport.handlesByHost["192.168.8.101"]!
        let p3Handle = djiTransport.handlesByHost["192.168.8.102"]!
        let actionHandle = djiTransport.handlesByHost["192.168.8.103"]!
        let p3Session = store.sessions[camP3.id]!
        let p4Session = store.sessions[camP4.id]!
        let actionSession = store.sessions[camAction.id]!
        let phoneSession = store.phoneSessions[camPhone.id]!

        // Enable inline preview on Pocket 4P, Pocket 3, and iPhone; leave Action 6 inline OFF.
        store.setInlinePreviewEnabled(true, for: camP4.id)
        store.setInlinePreviewEnabled(true, for: camP3.id)
        store.setInlinePreviewEnabled(true, for: camPhone.id)
        #expect(await waitUntilCondition { phoneBackend.previewStartCalls == 1 })

        #expect(p4Handle.startLiveViewCount == 1)
        #expect(p3Handle.startLiveViewCount == 0)
        #expect(p3Session.liveVideo.isWarmDecodingActive == true)
        #expect(p3Session.liveVideo.isPresentationActive == true)
        #expect(actionHandle.startLiveViewCount == 0)
        #expect(phoneBackend.previewStartCalls == 1)

        // Enter Woodstock: already-inline cameras MUST NOT double-start; Action 6 starts for Woodstock.
        let phoneStopsBeforeWoodstock = phoneBackend.previewStopCalls
        store.setWoodstockPreviewActive(true)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(p4Handle.startLiveViewCount == 1)
        #expect(p3Handle.startLiveViewCount == 0)
        #expect(p3Session.liveVideo.isWarmDecodingActive == true)
        #expect(actionHandle.startLiveViewCount == 1)
        #expect(phoneBackend.previewStartCalls == 1)

        // Exit Woodstock: inline-enabled cameras MUST stay active with zero stop/restart churn;
        // Action 6 detaches UI presentation without wire stop, and re-entering Woodstock sends
        // zero redundant `09/A8` packets to either Pocket 4P or Action 6.
        store.setWoodstockPreviewActive(false)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(p4Handle.stopLiveViewCount == 0)
        #expect(p4Session.isInlinePreviewEnabled == true)
        #expect(p4Session.isLivePreviewRequested == true)
        #expect(p3Session.liveVideo.isWarmDecodingActive == true)
        #expect(p3Session.liveVideo.isPresentationActive == true)
        #expect(p3Handle.startLiveViewCount == 0)
        #expect(p3Handle.stopLiveViewCount == 0)
        #expect(actionHandle.stopLiveViewCount == 0)
        #expect(actionSession.liveVideo.state == .idle)
        store.setWoodstockPreviewActive(true)
        #expect(p4Handle.startLiveViewCount == 1)
        #expect(actionHandle.startLiveViewCount == 1)
        store.setWoodstockPreviewActive(false)
        #expect(phoneSession.isInlinePreviewEnabled == true)
        #expect(phoneBackend.isPreviewStreaming == true)
        #expect(phoneBackend.previewStopCalls == phoneStopsBeforeWoodstock)

        for cam in [camP4, camP3, camAction, camPhone] {
            store.disconnectCamera(cam.id)
        }
        server.stop()
    }

    @Test("Hard recording safety: toggling, expanding, and thermal pausing while recording never stops or reRegisters")
    @MainActor
    func hardRecordingSafetyDuringPreviewTogglesExpandAndThermalPause() async {
        let djiTransport = InlineDJITestTransport()
        let phoneBridge = InlinePhoneLANBridge()
        let phoneBackend = InlinePhoneBackend()
        let server = PhoneCameraServer(transport: phoneBridge, backend: phoneBackend, telemetryInterval: .zero)
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let camP4 = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let camP3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.102")
        let camPhone = KitCamera(nickname: "Stage iPhone", family: .iPhoneCamera, modelName: "iPhone 18 Pro", lastKnownHost: "192.168.8.150", lastKnownPort: PhoneCameraProtocol.defaultPort)

        let store = StageControllerStore(
            transport: djiTransport,
            phoneTransport: phoneBridge,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camP4, camP3, camPhone])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(keepaliveInterval: .zero)
        )
        store.applyThermalLevel(.nominal)

        await store.connectCamera(camP4.id)
        await store.connectCamera(camP3.id)
        await store.connectCamera(camPhone.id)

        let p4Session = store.sessions[camP4.id]!
        let p3Session = store.sessions[camP3.id]!
        let phoneSession = store.phoneSessions[camPhone.id]!
        let p4Handle = djiTransport.handlesByHost["192.168.8.101"]!
        let p3Handle = djiTransport.handlesByHost["192.168.8.102"]!

        // Put all 3 cameras into confirmed recording state.
        djiTransport.onFrameByHost["192.168.8.101"]?(makeInlineDJIStatusFrame(recording: true))
        djiTransport.onFrameByHost["192.168.8.102"]?(makeInlineDJIStatusFrame(recording: true))
        let phoneStartOutcome = await phoneSession.startRecording()
        #expect(phoneStartOutcome == .confirmed)
        #expect(p4Session.telemetry.recording.isConfirmedRecording == true)
        #expect(p3Session.telemetry.recording.isConfirmedRecording == true)
        #expect(phoneSession.telemetry.recording.isConfirmedRecording == true)

        // Rapidly toggle inline preview ON/OFF, expand/dismiss, and cycle thermal levels while rolling.
        store.setInlinePreviewEnabled(true, for: camP4.id)
        store.setInlinePreviewEnabled(true, for: camP3.id)
        store.setInlinePreviewEnabled(true, for: camPhone.id)
        #expect(await waitUntilCondition { phoneBackend.isPreviewStreaming })

        store.setExpandedInlinePreviewCamera(camP3.id)
        store.setExpandedInlinePreviewCamera(camPhone.id)
        store.setExpandedInlinePreviewCamera(nil)

        store.applyThermalLevel(.serious)
        store.applyThermalLevel(.critical)
        #expect(await waitUntilCondition { !phoneBackend.isPreviewStreaming && phoneSession.previewState == .pausedForThermal })
        store.applyThermalLevel(.nominal)
        #expect(await waitUntilCondition { phoneBackend.isPreviewStreaming })

        store.setInlinePreviewEnabled(false, for: camP4.id)
        store.setInlinePreviewEnabled(false, for: camP3.id)
        store.setInlinePreviewEnabled(false, for: camPhone.id)
        #expect(await waitUntilCondition { !phoneBackend.isPreviewStreaming })

        // Transient expand + dismiss while inline preview is OFF must also never stop recording.
        store.setExpandedInlinePreviewCamera(camP4.id)
        store.setExpandedInlinePreviewCamera(nil)
        store.setExpandedInlinePreviewCamera(camP3.id)
        store.setExpandedInlinePreviewCamera(nil)

        // HARD RECORDING SAFETY ASSERTIONS:
        let p4SentStop = hasStopRecordingFrame(p4Handle)
        let p3SentStop = hasStopRecordingFrame(p3Handle)
        #expect(p4SentStop == false)
        #expect(p3SentStop == false)
        #expect(p4Handle.recoverStalledCount == 0)
        #expect(p3Handle.recoverStalledCount == 0)
        // Both Pocket 4 Pro (N25) and Pocket 3 warm VT must send ZERO startLiveView / stopLiveView
        // commands while recording.
        #expect(p4Handle.startLiveViewCount == 0)
        #expect(p4Handle.stopLiveViewCount == 0)
        #expect(p3Handle.startLiveViewCount == 0)
        #expect(p3Handle.stopLiveViewCount == 0)
        #expect(phoneBackend.stopRecordingCalls == 0)
        #expect(phoneBackend.isRecording == true)
        #expect(p4Session.telemetry.recording.isConfirmedRecording == true)
        #expect(p3Session.telemetry.recording.isConfirmedRecording == true)
        #expect(phoneSession.telemetry.recording.isConfirmedRecording == true)

        store.disconnectCamera(camP4.id)
        store.disconnectCamera(camP3.id)
        store.disconnectCamera(camPhone.id)
        server.stop()
    }

    @Test("Adversarial hardening: Pocket 3 warm VT survives serious cap, playback return skips paused previews, link drop frees slot, and disable/save order is exact")
    @MainActor
    func adversarialHardeningScenarios() async {
        let djiTransport = InlineDJITestTransport()
        let cam1 = KitCamera(nickname: "Pocket 4P", family: .djiStation, modelName: "Osmo Pocket 4 Pro", lastKnownHost: "192.168.8.101")
        let cam2 = KitCamera(nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", lastKnownHost: "192.168.8.102")
        let camP3 = KitCamera(nickname: "Pocket 3", family: .djiStation, modelName: "Osmo Pocket 3", lastKnownHost: "192.168.8.103")
        let cam4 = KitCamera(nickname: "Osmo Nano", family: .djiStation, modelName: "Osmo Nano", lastKnownHost: "192.168.8.104")

        let failingStore = FailingShowKitStore(
            initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam1, cam2, camP3, cam4])
        )
        let store = StageControllerStore(
            transport: djiTransport,
            persistence: failingStore,
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero, reconnectDelays: [.milliseconds(20)])
        )
        store.applyThermalLevel(.nominal)
        for cam in [cam1, cam2, camP3, cam4] {
            await store.connectCamera(cam.id)
        }
        djiTransport.onFrameByHost["192.168.8.101"]?(makeInlineDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.102"]?(makeInlineDJIStatusFrame(recording: false))
        djiTransport.onFrameByHost["192.168.8.103"]?(makeInlineDJIStatusFrame(recording: true))
        djiTransport.onFrameByHost["192.168.8.104"]?(makeInlineDJIStatusFrame(recording: false))

        let s1 = store.sessions[cam1.id]!
        let sP3 = store.sessions[camP3.id]!
        let s4 = store.sessions[cam4.id]!
        let h4 = djiTransport.handlesByHost["192.168.8.104"]!

        // 1. Pocket 3 in slot 2 under .serious MUST pause presentation WITHOUT resetting warm VT!
        var warmResetCount = 0
        sP3.liveVideo.onWarmDecoderReset = { warmResetCount += 1 }
        #expect(store.setInlinePreviewEnabled(true, for: cam1.id) == true)
        #expect(store.setInlinePreviewEnabled(true, for: cam2.id) == true)
        #expect(store.setInlinePreviewEnabled(true, for: camP3.id) == true)
        #expect(store.setInlinePreviewEnabled(true, for: cam4.id) == true)
        let h4StartsBeforeSerious = h4.startLiveViewCount

        store.applyThermalLevel(.serious)
        #expect(sP3.liveVideo.policy.decodeEnabled == true)
        #expect(sP3.liveVideo.policy.presentationPausedForThermal == true)
        #expect(sP3.liveVideo.policy.canPresentVideo == false)
        #expect(sP3.liveVideo.state == .pausedForThermal)
        #expect(sP3.liveVideo.isWarmDecodingActive == true)
        #expect(warmResetCount == 0)

        // 2. Thermally paused periodic-GOP cam4 must be skipped by restoreLiveViewAfterMediaBrowse().
        #expect(s4.liveVideo.policy.canPresentVideo == false)
        #expect(s4.restoreLiveViewAfterMediaBrowse() == false)
        #expect(h4.startLiveViewCount == h4StartsBeforeSerious)

        // 3. Disabling cap-paused cam4 MUST NOT send a spurious startLiveView before stopping!
        #expect(store.setInlinePreviewEnabled(false, for: cam4.id) == true)
        #expect(h4.startLiveViewCount == h4StartsBeforeSerious)
        #expect(s4.liveVideo.state == .idle)

        // 4. Unexpected link drop on slot-0 cam1 clears its slot and promotes Pocket 3 immediately,
        // and reconnect under .serious MUST NOT auto-restore remembered preview for cam1!
        #expect(store.setRememberInlinePreviewPerCamera(true) == true)
        s1.scheduleReconnect(reason: "Simulated drop")
        #expect(store.isInlinePreviewEnabled(for: cam1.id) == false)
        #expect(sP3.liveVideo.policy.presentationPausedForThermal == false)
        #expect(sP3.liveVideo.policy.canPresentVideo == true)
        #expect(await waitUntilCondition { s1.linkStatus.isConnected })
        #expect(store.isInlinePreviewEnabled(for: cam1.id) == false)

        // 5. Persistence failure when toggling remembered preference rolls back cleanly and returns false.
        failingStore.failSaves = true
        let toggleFailed = store.setInlinePreviewEnabled(false, for: cam2.id)
        #expect(toggleFailed == false)
        #expect(store.isInlinePreviewEnabled(for: cam2.id) == true)
        let savedCam2Pref = store.kit.cameras.first(where: { $0.id == cam2.id })?.inlinePreviewPreferred ?? false
        #expect(savedCam2Pref == true)
        failingStore.failSaves = false

        // 6. disableAllInlinePreviews clears demand BEFORE relaxing policy (zero spurious starts).
        store.setInlinePreviewEnabled(true, for: cam4.id)
        let h4StartsBeforeDisableAll = h4.startLiveViewCount
        store.disableAllInlinePreviews()
        #expect(store.inlinePreviewEnabledIDs.isEmpty)
        #expect(h4.startLiveViewCount == h4StartsBeforeDisableAll)

        for cam in [cam1, cam2, camP3, cam4] {
            store.disconnectCamera(cam.id)
        }
    }
}
