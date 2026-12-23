import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - In-Memory Loopback Transport & Backend Fakes

@MainActor
private final class LoopbackBackend: PhoneCameraNodeBackend {
    let nodeID = UUID()
    var deviceName = "Stage iPhone 18"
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
    var resolution: PresetResolution = .p4K
    var frameRate: Int = 30
    var fragmentInterval: Double = 2.0
    var batteryPercent: Int? = 84
    var isCharging: Bool? = true
    var storageFreeMB: Int? = 128_000
    var storageTotalMB: Int? = 256_000
    var thermalState: PhoneThermalState = .nominal
    var timecode: String? = "19:30:00:00"
    var audioLeft: Double? = -18.0
    var audioRight: Double? = -17.5
    var isPreviewStreaming = false
    var startCalls = 0
    var stopCalls = 0
    var lensCalls: [PhoneCameraLens] = []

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
            resolution: resolution,
            frameRate: Double(frameRate),
            movieFragmentIntervalSeconds: fragmentInterval,
            batteryPercent: batteryPercent,
            isCharging: isCharging,
            storageFreeMB: storageFreeMB,
            storageTotalMB: storageTotalMB,
            recordRemainingSeconds: 7200,
            thermalState: thermalState,
            timecode: timecode,
            audioLeftDBFS: audioLeft,
            audioRightDBFS: audioRight,
            isPreviewStreaming: isPreviewStreaming,
            serverPort: serverPort
        )
    }

    func startRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        startCalls += 1
        isRecording = true
        recordingElapsedSeconds = 12
        activeTakeID = UUID()
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func stopRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        stopCalls += 1
        isRecording = false
        recordingElapsedSeconds = 0
        activeTakeID = nil
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func selectLens(_ lens: PhoneCameraLens) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        lensCalls.append(lens)
        activeLens = lens
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setFormat(resolution: PresetResolution, frameRate: Int) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        self.resolution = resolution
        self.frameRate = frameRate
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setPreviewStreaming(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) {
        isPreviewStreaming = enabled
    }
}

@MainActor
private final class LoopbackServerClientHandle: PhoneCameraServerClientHandle {
    let clientID = UUID()
    let remoteDescription = "192.168.8.175:51000"
    var isClosed = false
    var onDeliverToController: ((Data) -> Void)?
    var onControllerSideClosed: (() -> Void)?

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        onDeliverToController?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onControllerSideClosed?()
    }
}

@MainActor
private final class LoopbackControllerHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    var isClosed = false
    var sentPayloads: [Data] = []
    var onDeliverToServer: ((Data) -> Void)?
    var onServerSideClosed: (() -> Void)?
    var onDisconnectCallback: (@MainActor (String?) -> Void)?

    init(host: String, port: UInt16) {
        self.resolvedHost = host
        self.resolvedPort = port
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        sentPayloads.append(data)
        onDeliverToServer?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onServerSideClosed?()
    }

    func simulateUnexpectedDrop(reason: String = "Wi-Fi drop") {
        guard !isClosed else { return }
        isClosed = true
        onServerSideClosed?()
        onDisconnectCallback?(reason)
    }
}

/// Connects a `PhoneCameraServer` and `PhoneCameraSession` directly in memory with zero sockets.
@MainActor
private final class InMemoryPhoneLANBridge: PhoneCameraTransport, PhoneCameraServerTransport {
    var listeningPort: UInt16?
    var advertisedServiceName: String?
    var advertisedTXTRecord: [String: String] = [:]
    var discoveredNodes: [PhoneCameraDiscoveredNode] = []
    var failNextConnectAttempts = 0
    var activeControllerHandles: [LoopbackControllerHandle] = []
    var onListenerStateChange: (@MainActor (PhoneCameraListenerState) -> Void)?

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
        advertisedServiceName = bonjourServiceName
        advertisedTXTRecord = txtRecord
        onListenerStateChange = onStateChange
        onServerClientConnected = onClientConnected
        onStateChange(.ready(port: port))
        return port
    }

    func stopListening() {
        listeningPort = nil
        onServerClientConnected = nil
    }

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> {
        let nodes = discoveredNodes
        return AsyncStream { continuation in
            for node in nodes {
                continuation.yield(.discovered(node))
            }
            continuation.finish()
        }
    }

    func stopBonjourBrowse() {}

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        if failNextConnectAttempts > 0 {
            failNextConnectAttempts -= 1
            throw PhoneCameraTransportError.connectionFailed("Simulated LAN outage")
        }
        guard let onServerClientConnected else {
            throw PhoneCameraTransportError.connectionFailed("Node not listening")
        }
        return makePair(
            host: host,
            port: port,
            onData: onData,
            onDisconnect: onDisconnect,
            serverAccept: onServerClientConnected
        )
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        guard advertisedServiceName == bonjourServiceName else {
            throw PhoneCameraTransportError.connectionFailed("Bonjour service not found")
        }
        return try await connect(
            host: "192.168.8.150",
            port: listeningPort ?? PhoneCameraProtocol.defaultPort,
            onData: onData,
            onDisconnect: onDisconnect
        )
    }

    private func makePair(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void,
        serverAccept: @MainActor (
            any PhoneCameraServerClientHandle,
            @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
        ) -> Void
    ) -> LoopbackControllerHandle {
        let clientHandle = LoopbackControllerHandle(host: host, port: port)
        let serverClient = LoopbackServerClientHandle()
        clientHandle.onDisconnectCallback = onDisconnect

        var serverOnData: (@MainActor (Data) -> Void)?
        var serverOnClose: (@MainActor () -> Void)?

        serverClient.onDeliverToController = { data in
            Task { @MainActor in
                guard !clientHandle.isClosed else { return }
                onData(data)
            }
        }
        serverClient.onControllerSideClosed = {
            Task { @MainActor in
                guard !clientHandle.isClosed else { return }
                clientHandle.isClosed = true
                onDisconnect("Server closed connection")
            }
        }
        clientHandle.onDeliverToServer = { data in
            Task { @MainActor in
                guard !serverClient.isClosed else { return }
                serverOnData?(data)
            }
        }
        clientHandle.onServerSideClosed = {
            Task { @MainActor in
                guard !serverClient.isClosed else { return }
                serverClient.isClosed = true
                serverOnClose?()
            }
        }

        serverAccept(serverClient) { onInbound, onClosed in
            serverOnData = onInbound
            serverOnClose = onClosed
        }
        activeControllerHandles.append(clientHandle)
        return clientHandle
    }
}

// MARK: - Minimal DJI Fake for Mixed-Vendor Group Record Tests

@MainActor
private final class MixedTestDJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0x2000

    init(host: String) { self.host = host }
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
    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class MixedTestDJITransport: DJIStationTransport {
    var reachableHost = "192.168.8.101"
    var onFrame: (@MainActor (Duml.Frame) -> Void)?

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { host == reachableHost }
    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        self.onFrame = onFrame
        let handle = MixedTestDJIHandle(host: host)
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x02 else { return }
            let wantRec = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                var payload = [UInt8](repeating: 0, count: 58)
                payload[0] = wantRec ? 0x81 : 0x01
                payload[57] = 0x01
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq &+ 1,
                    flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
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

// MARK: - Test Suite

@Suite("Issue #27 iPhone Camera Mode, LAN Protocol & Reconnect Safety", .serialized)
struct PhoneCameraTests {

    @Test("Binary frame codec handles 1-byte partial chunks, coalesced frames, previews, and malformed headers")
    func protocolFramingAndErrorValidation() throws {
        let reqID = UUID()
        let startCmd = PhoneCameraCommand.startRecording(requestID: reqID)
        let stopCmd = PhoneCameraCommand.stopRecording(requestID: UUID())
        let preview = PhonePreviewFrame(
            sequence: 42,
            width: 640,
            height: 360,
            codec: .jpeg,
            data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0xFF, 0xD9])
        )

        let f1 = try PhoneCameraFrameCodec.encodeCommand(startCmd)
        let f2 = try PhoneCameraFrameCodec.encodeCommand(stopCmd)
        let f3 = try PhoneCameraFrameCodec.encodePreview(preview)

        // Feed combined stream 1 byte at a time to verify partial header & payload handling.
        var combined = Data()
        combined.append(f1)
        combined.append(f2)
        combined.append(f3)

        var decoder = PhoneCameraFrameDecoder()
        var decoded: [PhoneCameraWireFrame] = []
        for byte in combined {
            decoded.append(contentsOf: try decoder.append(Data([byte])))
        }

        #expect(decoded.count == 3)
        guard case .controlJSON(let p1) = decoded[0],
              case .controlJSON(let p2) = decoded[1],
              case .preview(let p3) = decoded[2]
        else {
            Issue.record("Unexpected frame kinds")
            return
        }
        #expect(try PhoneCameraFrameCodec.decodeCommand(p1) == startCmd)
        #expect(try PhoneCameraFrameCodec.decodeCommand(p2) == stopCmd)
        #expect(p3 == preview)

        // Verify startRecording and stopRecording serialize distinct command types (never a toggle).
        let json1 = String(decoding: p1, as: UTF8.self)
        let json2 = String(decoding: p2, as: UTF8.self)
        #expect(json1.contains("\"startRecording\""))
        #expect(json2.contains("\"stopRecording\""))
        #expect(!json1.contains("toggle"))
        #expect(!json2.contains("toggle"))

        // Malformed magic rejected.
        var badMagicDecoder = PhoneCameraFrameDecoder()
        let badMagic = Data([0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x02])
        #expect(throws: PhoneCameraFrameError.invalidMagic) {
            _ = try badMagicDecoder.append(badMagic)
        }

        // Unsupported version rejected.
        var badVersionDecoder = PhoneCameraFrameDecoder()
        let badVersion = Data(PhoneCameraProtocol.magicBytes + [0x99, 0x01, 0x00, 0x00, 0x00, 0x02])
        #expect(throws: PhoneCameraFrameError.unsupportedVersion(0x99)) {
            _ = try badVersionDecoder.append(badVersion)
        }

        // Unknown frame kind rejected.
        var badKindDecoder = PhoneCameraFrameDecoder()
        let badKind = Data(PhoneCameraProtocol.magicBytes + [0x01, 0x7F, 0x00, 0x00, 0x00, 0x02])
        #expect(throws: PhoneCameraFrameError.unknownFrameKind(0x7F)) {
            _ = try badKindDecoder.append(badKind)
        }

        // Oversized length prefix rejected before allocating.
        var oversizedDecoder = PhoneCameraFrameDecoder()
        let oversized = Data(PhoneCameraProtocol.magicBytes + [0x01, 0x01, 0x7F, 0xFF, 0xFF, 0xFF])
        #expect(throws: PhoneCameraFrameError.payloadTooLarge(0x7FFF_FFFF)) {
            _ = try oversizedDecoder.append(oversized)
        }
    }

    @Test("Separate start/stop semantics, auth token scoping, and honest unknown state before welcome")
    @MainActor
    func separateStartStopAuthAndUnknownState() async {
        let bridge = InMemoryPhoneLANBridge()
        let backend = LoopbackBackend()
        let server = PhoneCameraServer(
            transport: bridge,
            backend: backend,
            authTokenProvider: { "stage-2026" },
            telemetryInterval: .zero
        )
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let cam = KitCamera(
            nickname: "iPhone Main",
            role: "Handheld",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )

        // Wrong passcode must be rejected; recording state remains `.unknown`.
        let badSession = PhoneCameraSession(
            camera: cam,
            transport: bridge,
            authTokenProvider: { "wrong-pass" },
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        #expect(badSession.telemetry.recording == .unknown)
        await badSession.connect()
        #expect(!badSession.linkStatus.isConnected)
        #expect(badSession.telemetry.recording == .unknown)
        #expect(badSession.lastError?.contains("Passcode") == true)

        // Matching passcode authenticates and confirms `.stopped`.
        let session = PhoneCameraSession(
            camera: cam,
            transport: bridge,
            authTokenProvider: { "stage-2026" },
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        #expect(session.telemetry.recording == .unknown)
        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .stopped)

        // Explicit startRecording starts recording.
        let start1 = await session.startRecording()
        #expect(start1 == .confirmed)
        #expect(backend.isRecording == true)
        #expect(backend.startCalls == 1)
        #expect(session.telemetry.recording.isConfirmedRecording)

        // Calling startRecording a second time MUST NOT toggle/stop recording.
        let start2 = await session.startRecording()
        #expect(start2 == .confirmed)
        #expect(backend.isRecording == true)
        #expect(backend.stopCalls == 0)

        // Explicit stopRecording stops recording.
        let stop1 = await session.stopRecording()
        #expect(stop1 == .confirmed)
        #expect(backend.isRecording == false)
        #expect(backend.stopCalls == 1)
        #expect(session.telemetry.recording == .stopped)

        // Calling stopRecording a second time MUST NOT toggle/start recording.
        let stop2 = await session.stopRecording()
        #expect(stop2 == .confirmed)
        #expect(backend.isRecording == false)
        #expect(backend.startCalls == 1)

        session.disconnect()
        server.stop()
    }

    @Test("Disconnecting or dropping link during recording NEVER stops recording; reconnect re-syncs .recording")
    @MainActor
    func reconnectDuringRecordingSafety() async {
        let bridge = InMemoryPhoneLANBridge()
        let backend = LoopbackBackend()
        let server = PhoneCameraServer(
            transport: bridge,
            backend: backend,
            telemetryInterval: .zero
        )
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let cam = KitCamera(
            nickname: "iPhone Stage",
            role: "Wide",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: bridge,
            timing: .init(
                commandTimeout: .seconds(5),
                keepaliveInterval: .zero,
                reconnectDelays: [.milliseconds(15), .milliseconds(25)]
            )
        )

        await session.connect()
        #expect(await session.startRecording() == .confirmed)
        #expect(backend.isRecording == true)
        let originalTakeID = backend.activeTakeID

        // 1. Intentional local disconnect MUST NOT stop recording on the iPhone node.
        session.disconnect()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(backend.isRecording == true)
        #expect(backend.stopCalls == 0)
        #expect(backend.activeTakeID == originalTakeID)
        #expect(session.telemetry.recording == .unknown)

        // 2. Manual reconnect immediately re-syncs `.recording` without interrupting take.
        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect(backend.isRecording == true)
        #expect(backend.activeTakeID == originalTakeID)

        // 3. Unexpected Wi-Fi drop triggers bounded reconnect without stopping recording.
        bridge.failNextConnectAttempts = 1
        bridge.activeControllerHandles.last?.simulateUnexpectedDrop(reason: "Router roam")
        #expect(session.telemetry.recording == .unknown)
        #expect(backend.isRecording == true)
        #expect(backend.stopCalls == 0)

        // Wait for automatic reconnect attempt 2 to succeed.
        let reconnectDeadline = ContinuousClock.now + .seconds(3)
        while !session.linkStatus.isConnected && ContinuousClock.now < reconnectDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .recording(elapsedSeconds: 12))
        #expect(backend.isRecording == true)
        #expect(backend.stopCalls == 0)
        #expect(backend.activeTakeID == originalTakeID)

        session.disconnect()
        server.stop()
    }

    @Test("Lens selection validates hardware availability, blocks changes while recording, and updates telemetry + preview")
    @MainActor
    func lensValidationTelemetryAndPreview() async {
        let bridge = InMemoryPhoneLANBridge()
        let backend = LoopbackBackend()
        let server = PhoneCameraServer(
            transport: bridge,
            backend: backend,
            telemetryInterval: .zero
        )
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))

        let cam = KitCamera(
            nickname: "iPhone Close",
            role: "Close-up",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: bridge,
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        await session.connect()

        // Verify telemetry populated from welcome.
        #expect(session.telemetry.batteryPercent == 84)
        #expect(session.telemetry.isCharging == true)
        #expect(session.telemetry.storageFreeMB == 128_000)
        #expect(session.telemetry.frameRate == 30.0)
        #expect(session.activeLens == .wide)
        #expect(session.availableLenses.map(\.lens) == [.ultraWide, .wide])
        #expect(session.thermalState == .nominal)
        #expect(session.timecode == "19:30:00:00")
        #expect(session.audioLevels?.leftDBFS == -18.0)

        // Unavailable lens (.telephoto) is rejected cleanly.
        let badLens = await session.selectLens(.telephoto)
        #expect(badLens == false)
        #expect(session.activeLens == .wide)
        #expect(backend.lensCalls.isEmpty)

        // Available lens (.ultraWide) succeeds while stopped.
        let goodLens = await session.selectLens(.ultraWide)
        #expect(goodLens == true)
        #expect(session.activeLens == .ultraWide)
        #expect(backend.activeLens == .ultraWide)

        // Switching lens while recording is blocked to protect the active QuickTime movie.
        #expect(await session.startRecording() == .confirmed)
        let blockedLens = await session.selectLens(.wide)
        #expect(blockedLens == false)
        #expect(session.activeLens == .ultraWide)
        #expect(backend.isRecording == true)

        @MainActor
        func waitUntil(timeoutMs: Int = 1000, _ condition: @MainActor () -> Bool) async {
            let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
            while !condition() && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Inline live preview on the main Controls screen works independently of Woodstock mosaic.
        session.setInlinePreviewEnabled(true)
        await waitUntil { backend.isPreviewStreaming }
        #expect(backend.isPreviewStreaming == true)
        let jpegBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xAA, 0xBB, 0xFF, 0xD9])
        server.broadcastPreviewFrame(PhonePreviewFrame(sequence: 1, width: 640, height: 360, codec: .jpeg, data: jpegBytes))
        await waitUntil { session.previewFramesReceived == 1 }
        #expect(session.latestPreviewJPEG == jpegBytes)
        #expect(session.previewState == .streaming)
        #expect(session.previewFramesReceived == 1)

        // Opening and closing Woodstock mosaic preserves the user's inline Controls preview toggle.
        session.setLivePreviewActive(true)
        session.setLivePreviewActive(false)
        try? await Task.sleep(for: .milliseconds(25))
        #expect(session.isInlinePreviewEnabled == true)
        #expect(session.isLivePreviewRequested == true)
        #expect(backend.isPreviewStreaming == true)

        // Critical thermal policy pauses preview cleanly and clears stale cached frame while recording keeps running.
        session.applyPreviewPolicy(PreviewThermalPolicy.policy(for: .critical, paneIndex: 0))
        await waitUntil { !backend.isPreviewStreaming && session.previewState == .pausedForThermal }
        #expect(session.previewState == .pausedForThermal)
        #expect(session.latestPreviewJPEG == nil)
        #expect(backend.isPreviewStreaming == false)
        #expect(backend.isRecording == true)

        // Restore preview policy, deliver a frame, then verify phone-side thermal pause also clears stale JPEG.
        session.applyPreviewPolicy(PreviewThermalPolicy.policy(for: .nominal, paneIndex: 0))
        await waitUntil { backend.isPreviewStreaming }
        server.broadcastPreviewFrame(PhonePreviewFrame(sequence: 2, width: 640, height: 360, codec: .jpeg, data: jpegBytes))
        await waitUntil { session.latestPreviewJPEG == jpegBytes }
        #expect(session.latestPreviewJPEG == jpegBytes)
        backend.thermalState = .critical
        backend.isPreviewStreaming = false
        server.broadcastStatus()
        await waitUntil { session.latestPreviewJPEG == nil && session.previewState == .pausedForThermal }
        #expect(session.latestPreviewJPEG == nil)
        #expect(session.previewState == .pausedForThermal)

        // Turning off inline preview clears preview state cleanly without stopping recording.
        session.setInlinePreviewEnabled(false)
        #expect(session.isLivePreviewRequested == false)
        #expect(session.previewState == .idle)
        #expect(backend.isRecording == true)

        session.disconnect()
        server.stop()
    }

    @Test("StageControllerStore integrates iPhone nodes with Bonjour discovery, Start All, and confirmed Stop All alongside DJI")
    @MainActor
    func mixedVendorStoreAndGroupRecordIntegration() async throws {
        let bridge = InMemoryPhoneLANBridge()
        let backend = LoopbackBackend()
        let server = PhoneCameraServer(
            transport: bridge,
            backend: backend,
            telemetryInterval: .zero
        )
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))
        bridge.discoveredNodes = [
            PhoneCameraDiscoveredNode(
                serviceName: "Stage iPhone",
                displayName: "Stage iPhone",
                nodeID: backend.nodeID,
                host: "192.168.8.150",
                port: PhoneCameraProtocol.defaultPort,
                modelName: "iPhone18,2"
            )
        ]

        let djiTransport = MixedTestDJITransport()
        let verifiedCaps: [CameraCapability: CapabilitySupport] = [
            .joinShowNetwork: .confirmed,
            .startStopRecording: .confirmed,
            .recordingState: .confirmed,
        ]
        let djiCam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: verifiedCaps
        )

        let store = StageControllerStore(
            transport: djiTransport,
            phoneTransport: bridge,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [djiCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [], capabilityTestHold: .milliseconds(10))
        )

        // Connect DJI and report stopped.
        await store.connectCamera(djiCam.id)
        var djiStatus = [UInt8](repeating: 0, count: 58)
        djiStatus[0] = 0x01
        djiStatus[57] = 0x01
        djiTransport.onFrame?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
            flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: djiStatus
        ))

        @MainActor
        func waitUntil(timeoutMs: Int = 3000, _ condition: @MainActor () -> Bool) async {
            let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
            while !condition() && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Discover and add iPhone Camera Node via Bonjour.
        store.startPhoneBonjourBrowse()
        await waitUntil { !store.discoveredPhoneNodes.isEmpty }
        #expect(store.discoveredPhoneNodes.count == 1)
        let discoveredNode = try #require(store.discoveredPhoneNodes.first)

        let addOutcome = await store.addPhoneCameraFromDiscovery(
            discoveredNode,
            nickname: "iPhone Side",
            role: "Handheld"
        )
        #expect(addOutcome?.connected == true)
        guard let phoneID = addOutcome?.camera.id,
              let phoneSession = store.phoneSessions[phoneID]
        else {
            Issue.record("Expected iPhone session to be registered in store")
            return
        }

        // Run 3 s capability test to hardware-verify the iPhone node before group record.
        let verified = await phoneSession.runCapabilityTest()
        #expect(verified == true)
        #expect(phoneSession.camera.isHardwareVerified == true)

        // Both DJI and iPhone are now eligible for Start All.
        #expect(store.allOrderedSessions.count == 2)
        #expect(store.groupEligibility.startCount == 2)

        let startResult = await store.startAllEligible()
        #expect(startResult?.isFullSuccess == true)
        #expect(Set(startResult?.confirmedCameraIDs ?? []) == Set([djiCam.id, phoneID]))
        #expect(backend.isRecording == true)
        #expect(store.activeTake?.cameras.count == 2)

        // Confirmed Stop All remains valid even when routine 1 Hz elapsedSeconds ticks arrive
        // between prepareStopAll() and confirmStopAll().
        let stopPlan = store.prepareStopAll()
        #expect(stopPlan != nil)
        #expect(Set(stopPlan?.targetCameraIDs ?? []) == Set([djiCam.id, phoneID]))

        backend.recordingElapsedSeconds = 13
        server.broadcastStatus()
        await waitUntil { phoneSession.telemetry.recording == .recording(elapsedSeconds: 13) }
        backend.recordingElapsedSeconds = 14
        server.broadcastStatus()
        await waitUntil { phoneSession.telemetry.recording == .recording(elapsedSeconds: 14) }
        #expect(phoneSession.telemetry.recording == .recording(elapsedSeconds: 14))

        let stopResult = await store.confirmStopAll(stopPlan)
        #expect(stopResult?.isFullSuccess == true)
        #expect(backend.isRecording == false)
        #expect(store.activeTake == nil)

        store.disconnectCamera(djiCam.id)
        store.disconnectCamera(phoneID)
        server.stop()
    }

    @Test("Take-ID binding rejects stale remote Stop, guards capability test, and prevents Bonjour verification transfer")
    @MainActor
    func takeBindingCapabilityGuardAndBonjourIdentityIsolation() async {
        let bridge = InMemoryPhoneLANBridge()
        let backend = LoopbackBackend()
        let server = PhoneCameraServer(
            transport: bridge,
            backend: backend,
            telemetryInterval: .zero
        )
        #expect(server.start(preferredPort: PhoneCameraProtocol.defaultPort, serviceName: "Stage iPhone"))
        #expect(server.isListenerReady == true)

        let cam = KitCamera(
            nickname: "iPhone A",
            role: "Wide",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: bridge,
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [], capabilityTestHold: .milliseconds(250))
        )
        await session.connect()

        // 1. Start take A, then replace activeTakeID on the node (simulating local stop + restart).
        #expect(await session.startRecording() == .confirmed)
        let takeA = session.activeTakeID
        #expect(takeA != nil)

        let takeB = UUID()
        backend.activeTakeID = takeB
        // Stale Stop bound to takeA MUST be refused by the server without stopping takeB.
        let staleStop = await session.stopRecording(expectedTakeID: takeA)
        if case .refused = staleStop {
            // Expected refusal.
        } else {
            Issue.record("Expected stale Stop bound to takeA to be refused, got \(staleStop)")
        }
        #expect(backend.isRecording == true)
        #expect(backend.activeTakeID == takeB)

        // Now Stop with refreshed takeB succeeds cleanly.
        #expect(await session.stopRecording() == .confirmed)
        #expect(backend.isRecording == false)

        // 2. Capability test must NOT stop a different take started locally during the 3 s hold.
        let capTask = Task { @MainActor in
            await session.runCapabilityTest()
        }
        let startWaitDeadline = ContinuousClock.now + .seconds(2)
        while !backend.isRecording && ContinuousClock.now < startWaitDeadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        let replacementTake = UUID()
        backend.activeTakeID = replacementTake
        server.broadcastStatus()
        let capVerified = await capTask.value
        #expect(capVerified == false)
        #expect(backend.isRecording == true)
        #expect(backend.activeTakeID == replacementTake)

        // Clean up take before next check.
        #expect(await session.stopRecording() == .confirmed)
        session.disconnect()

        // 3. Two distinct Bonjour node UUIDs sharing the same service name must NOT transfer verification.
        let verifiedPhone = KitCamera(
            nickname: "Stage iPhone",
            role: "Wide",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.150",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            bonjourServiceName: "Stage iPhone",
            phoneNodeID: UUID(),
            capabilities: [
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
            ]
        )
        let store = StageControllerStore(
            transport: MixedTestDJITransport(),
            phoneTransport: bridge,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [verifiedPhone])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            phoneTiming: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        let replacementNode = PhoneCameraDiscoveredNode(
            serviceName: "Stage iPhone",
            displayName: "Stage iPhone",
            nodeID: backend.nodeID,
            host: "192.168.8.150",
            port: PhoneCameraProtocol.defaultPort,
            modelName: "iPhone18,2"
        )
        let added = await store.addPhoneCameraFromDiscovery(replacementNode, nickname: "Replacement iPhone", role: "Handheld")
        #expect(added?.connected == true)
        #expect(added?.camera.id != verifiedPhone.id)
        #expect(added?.camera.isHardwareVerified == false)
        #expect(store.kit.cameras.count == 2)

        // 4. Asynchronous listener failure updates server readiness and surfaces error.
        bridge.onListenerStateChange?(.failed("Address already in use"))
        #expect(server.isRunning == false)
        #expect(server.isListenerReady == false)
        #expect(server.lastError == "Address already in use")

        // 5. Listener recovering to `.ready` restores running state cleanly.
        bridge.onListenerStateChange?(.ready(port: PhoneCameraProtocol.defaultPort))
        #expect(server.isRunning == true)
        #expect(server.isListenerReady == true)
        #expect(server.lastError == nil)

        // 6. Conflicting Stop while recording transition is in flight is rejected (`busy`), not falsely confirmed.
        if let addedID = added?.camera.id, let addedSession = store.phoneSessions[addedID] {
            backend.isRecordingTransitionInFlight = true
            let startWhileBusy = await addedSession.startRecording()
            if case .refused = startWhileBusy {
                // Expected busy refusal.
            } else {
                Issue.record("Expected busy refusal during recording transition, got \(startWhileBusy)")
            }
            backend.isRecordingTransitionInFlight = false

            // 7. Distinct multicamSessionID per replacement session invalidates old Stop plans.
            let oldSessionID = addedSession.multicamSessionID
            let replacementSession = PhoneCameraSession(camera: added!.camera, transport: bridge)
            #expect(replacementSession.multicamSessionID != oldSessionID)

            // 8. Capability test refuses to hijack an operator take already rolling on the phone.
            backend.isRecording = true
            backend.activeTakeID = UUID()
            let capWhileLocalRec = await addedSession.runCapabilityTest()
            #expect(capWhileLocalRec == false)
            #expect(backend.isRecording == true)
            backend.isRecording = false
            backend.activeTakeID = nil

            store.disconnectCamera(addedID)
        }
        server.stop()
    }

    @Test("ShowKit Codable backward compatibility and DeviceRoleOverride resolution")
    func codableBackwardCompatibilityAndRoleOverride() throws {
        // Legacy v0.2 ShowKit JSON with no `deviceRoleOverride`, `lastKnownPort`, `bonjourServiceName`, or `phoneNodeID`.
        let legacyJSON = """
        {
          "showNetworkSSID": "SHOW-5G",
          "cameras": [
            {
              "id": "11111111-1111-4111-8111-111111111111",
              "nickname": "Pocket 4P",
              "role": "Wide",
              "family": "djiStation",
              "modelName": "Osmo Pocket 4 Pro",
              "lastKnownHost": "192.168.8.101",
              "capabilities": [
                "startStopRecording", "confirmed",
                "recordingState", "confirmed"
              ]
            }
          ],
          "preferences": {
            "lowBatteryWarningPercent": 20,
            "lowBatteryCriticalPercent": 10,
            "lowBatteryHapticEnabled": true,
            "keepScreenAwake": true,
            "woodstockAsymmetricLayout": true,
            "showTitle": "Spring Recital"
          }
        }
        """

        let decoded = try JSONDecoder().decode(ShowKit.self, from: Data(legacyJSON.utf8))
        #expect(decoded.showNetworkSSID == "SHOW-5G")
        #expect(decoded.preferences.deviceRoleOverride == .auto)
        #expect(decoded.cameras.count == 1)
        #expect(decoded.cameras[0].family == .djiStation)
        #expect(decoded.cameras[0].lastKnownPort == nil)
        #expect(decoded.cameras[0].bonjourServiceName == nil)
        #expect(decoded.cameras[0].phoneNodeID == nil)
        #expect(decoded.cameras[0].isHardwareVerified == true)

        // Role override resolution across iPad and iPhone.
        #expect(DeviceRoleOverride.auto.resolve(isPad: true) == .controller)
        #expect(DeviceRoleOverride.auto.resolve(isPad: false) == .camera)
        #expect(DeviceRoleOverride.controller.resolve(isPad: false) == .controller)
        #expect(DeviceRoleOverride.camera.resolve(isPad: true) == .camera)
    }
}
