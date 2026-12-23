import Foundation
import OpenCineCore
import Testing
@testable import StageCamKit

@MainActor
private final class SecurityTestBackend: PhoneCameraNodeBackend {
    let nodeID: UUID
    var deviceName = "Stage iPhone"
    var isRecording = false
    var isAudioAvailable: Bool? = true
    var recordingAlert: String?
    var audioLeft: Double? = -18.0
    var audioRight: Double? = -17.0
    var isPreviewStreaming = false
    var stopCalls = 0

    init(nodeID: UUID = UUID()) {
        self.nodeID = nodeID
    }

    func currentStatus(serverPort: UInt16) -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: deviceName,
            modelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            isRecording: isRecording,
            activeLens: .wide,
            availableLenses: [PhoneLensDescriptor(lens: .wide)],
            resolution: .p4K,
            frameRate: 30,
            audioLeftDBFS: isAudioAvailable == false ? nil : audioLeft,
            audioRightDBFS: isAudioAvailable == false ? nil : audioRight,
            isPreviewStreaming: isPreviewStreaming,
            serverPort: serverPort,
            platform: .ios,
            isAudioAvailable: isAudioAvailable,
            recordingAlert: recordingAlert
        )
    }

    func startRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        isRecording = true
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func stopRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        stopCalls += 1
        isRecording = false
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func selectLens(_ lens: PhoneCameraLens) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setFormat(resolution: PresetResolution, frameRate: Int) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setPreviewStreaming(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) {
        isPreviewStreaming = enabled
    }
}

@MainActor
private final class SecurityTestServerClientHandle: PhoneCameraServerClientHandle {
    let clientID = UUID()
    let remoteDescription = "192.168.8.150:52000"
    var isClosed = false
    var sentPayloads: [Data] = []
    var onDeliverToController: ((Data) -> Void)?
    var onClosed: (() -> Void)?

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        sentPayloads.append(data)
        onDeliverToController?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onClosed?()
    }
}

@MainActor
private final class SecurityTestServerTransport: PhoneCameraServerTransport {
    var listeningPort: UInt16?
    var startCount = 0
    var stateHandler: (@MainActor (PhoneCameraListenerState) -> Void)?
    var clientHandler: (@MainActor (
        any PhoneCameraServerClientHandle,
        @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
    ) -> Void)?
    var emitReadyOnStart = true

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
        startCount += 1
        let port = preferredPort ?? PhoneCameraProtocol.defaultPort
        listeningPort = port
        stateHandler = onStateChange
        clientHandler = onClientConnected
        if emitReadyOnStart {
            onStateChange(.ready(port: port))
        }
        return port
    }

    func stopListening() {
        listeningPort = nil
    }

    func simulateFailure(_ message: String) {
        listeningPort = nil
        stateHandler?(.failed(message))
    }

    func connectFakeClient() -> (
        handle: SecurityTestServerClientHandle,
        deliverFromController: @MainActor (Data) -> Void,
        disconnectController: @MainActor () -> Void
    ) {
        let handle = SecurityTestServerClientHandle()
        var inbound: (@MainActor (Data) -> Void)?
        var closed: (@MainActor () -> Void)?
        clientHandler?(handle) { onData, onClose in
            inbound = onData
            closed = onClose
        }
        return (
            handle,
            { data in inbound?(data) },
            { closed?() }
        )
    }
}

@MainActor
private final class SpyClientConnectionHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    var isClosed = false
    var sentRawChunks: [Data] = []
    var onSend: ((Data) -> Void)?
    var onDisconnect: (@MainActor (String?) -> Void)?

    init(host: String, port: UInt16) {
        self.resolvedHost = host
        self.resolvedPort = port
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        sentRawChunks.append(data)
        onSend?(data)
    }

    func close() {
        isClosed = true
    }
}

@MainActor
private final class SpyClientTransport: PhoneCameraTransport {
    var lastHandle: SpyClientConnectionHandle?
    var onDataCallback: (@MainActor (Data) -> Void)?
    var onServerReceive: ((Data, @MainActor (Data) -> Void) -> Void)?

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBonjourBrowse() {}

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let handle = SpyClientConnectionHandle(host: host, port: port)
        handle.onDisconnect = onDisconnect
        onDataCallback = onData
        handle.onSend = { [weak self] data in
            self?.onServerReceive?(data, onData)
        }
        lastHandle = handle
        return handle
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: bonjourServiceName, port: PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }
}

@Suite("Issue #133 Camera Node Security, Listener Recovery & Preview Freshness")
struct PhoneCameraSecurityAndResilienceTests {
    @Test("PhoneCameraServer fails closed on Keychain error and never authenticates client")
    @MainActor
    func serverFailsClosedOnKeychainError() async throws {
        let backend = SecurityTestBackend()
        let transport = SecurityTestServerTransport()
        let server = PhoneCameraServer(
            transport: transport,
            backend: backend,
            authTokenResultProvider: { .failure(SecretStoreError.osStatus(-25308)) },
            telemetryInterval: .zero,
            retryDelays: []
        )
        #expect(server.start(preferredPort: 47812, serviceName: "Stage iPhone"))

        let client = transport.connectFakeClient()
        let hello = try PhoneCameraFrameCodec.encodeCommand(
            .hello(
                protocolVersion: Int(PhoneCameraProtocol.protocolVersion),
                controllerID: UUID(),
                controllerName: "iPad",
                authToken: nil
            )
        )
        client.deliverFromController(hello)

        // Wait briefly for async hello handler to reject and close the socket.
        for _ in 0..<40 where !client.handle.isClosed {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(client.handle.isClosed)
        #expect(server.connectedClientCount == 0)

        var decoder = PhoneCameraFrameDecoder()
        var errorCode: String?
        for chunk in client.handle.sentPayloads {
            for frame in try decoder.append(chunk) {
                if case .controlJSON(let payload) = frame,
                   case .error(let code, _) = try PhoneCameraFrameCodec.decodeEvent(payload)
                {
                    errorCode = code
                }
            }
        }
        #expect(errorCode == "auth_unavailable")
        server.stop()
    }

    @Test("Revoking authenticated clients disconnects controllers without stopping recording")
    @MainActor
    func revokeAuthenticatedClientsPreservesRecording() async throws {
        let backend = SecurityTestBackend()
        backend.isRecording = true
        let transport = SecurityTestServerTransport()
        let server = PhoneCameraServer(
            transport: transport,
            backend: backend,
            authTokenResultProvider: { .success("old-pass") },
            telemetryInterval: .zero,
            retryDelays: []
        )
        #expect(server.start(preferredPort: 47812, serviceName: "Stage iPhone"))

        let client = transport.connectFakeClient()
        let hello = try PhoneCameraFrameCodec.encodeCommand(
            .hello(
                protocolVersion: Int(PhoneCameraProtocol.protocolVersion),
                controllerID: UUID(),
                controllerName: "iPad",
                authToken: "old-pass"
            )
        )
        client.deliverFromController(hello)

        for _ in 0..<40 where server.connectedClientCount == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.connectedClientCount == 1)

        server.revokeAuthenticatedClients(reason: "Passcode updated")
        for _ in 0..<40 where !client.handle.isClosed {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(client.handle.isClosed)
        #expect(server.connectedClientCount == 0)
        #expect(backend.isRecording == true)
        #expect(backend.stopCalls == 0)
        server.stop()
    }

    @Test("Listener failure triggers bounded retry and ensureListening recovers without stopping recording")
    @MainActor
    func listenerFailureRetriesAndEnsureListeningRecovers() async throws {
        let backend = SecurityTestBackend()
        backend.isRecording = true
        let transport = SecurityTestServerTransport()
        let server = PhoneCameraServer(
            transport: transport,
            backend: backend,
            telemetryInterval: .zero,
            retryDelays: [.milliseconds(20)],
            sleep: { duration in try await Task.sleep(for: duration) }
        )
        #expect(server.start(preferredPort: 47812, serviceName: "Stage iPhone"))
        #expect(transport.startCount == 1)
        #expect(server.isListenerReady == true)

        // Simulate iOS reclaiming the socket while recording.
        transport.simulateFailure("Socket reclaimed in background")
        #expect(server.isListenerReady == false)
        #expect(backend.isRecording == true)

        // Bounded automatic retry should re-open listener without stopping recording.
        for _ in 0..<50 where transport.startCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(transport.startCount == 2)
        #expect(server.isListenerReady == true)
        #expect(backend.isRecording == true)
        #expect(backend.stopCalls == 0)

        // Exhaust automatic retry budget, then verify foreground `ensureListening()` recovers cleanly.
        transport.simulateFailure("Second drop")
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(server.isListenerReady == false)
        #expect(server.ensureListening() == true)
        #expect(server.isListenerReady == true)
        #expect(backend.stopCalls == 0)
        server.stop()
    }

    @Test("PhoneCameraSession probes identity and refuses to send passcode to a mismatched node at a reassigned IP")
    @MainActor
    func peerIdentityVerifiedBeforeTransmittingPasscode() async throws {
        let expectedNodeID = UUID()
        let impostorNodeID = UUID()
        let camera = KitCamera(
            nickname: "Stage Right Phone",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.105",
            lastKnownPort: 47812,
            phoneNodeID: expectedNodeID
        )

        let transport = SpyClientTransport()
        var receivedCommands: [PhoneCameraCommand] = []
        transport.onServerReceive = { data, deliverToClient in
            var dec = PhoneCameraFrameDecoder()
            guard let frames = try? dec.append(data) else { return }
            for frame in frames {
                if case .controlJSON(let payload) = frame,
                   let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
                {
                    receivedCommands.append(cmd)
                    if case .probeIdentity(let reqID) = cmd {
                        let reply = PhoneCameraEvent.identity(
                            requestID: reqID,
                            nodeID: impostorNodeID,
                            deviceName: "Wrong Phone",
                            protocolVersion: Int(PhoneCameraProtocol.protocolVersion)
                        )
                        if let encoded = try? PhoneCameraFrameCodec.encodeEvent(reply) {
                            deliverToClient(encoded)
                        }
                    }
                }
            }
        }

        let session = PhoneCameraSession(
            camera: camera,
            transport: transport,
            authTokenProvider: { "top-secret-passcode" },
            timing: PhoneCameraSession.TimingPolicy(
                commandTimeout: .seconds(2),
                keepaliveInterval: .zero,
                reconnectDelays: []
            ),
            logStore: nil
        )

        await session.connect()

        #expect(session.linkStatus == .disconnected)
        let sawProbe = receivedCommands.contains { cmd in
            if case .probeIdentity = cmd { return true }
            return false
        }
        let sawHello = receivedCommands.contains { cmd in
            if case .hello = cmd { return true }
            return false
        }
        #expect(sawProbe)
        #expect(!sawHello)
        #expect(session.lastError?.contains("passcode was not sent") == true)
    }

    @Test("Frozen phone preview expires LIVE state independently of telemetry, and NO AUDIO / early-stop alerts mirror cleanly")
    @MainActor
    func monotonicPreviewFreshnessAndAudioAlertMirroring() async throws {
        let nodeID = UUID()
        let camera = KitCamera(
            nickname: "iPhone Cam",
            role: "Wide",
            family: .iPhoneCamera,
            modelName: "iPhone",
            lastKnownHost: "192.168.8.110",
            lastKnownPort: 47812,
            phoneNodeID: nodeID
        )

        let transport = SpyClientTransport()
        final class TestClock: @unchecked Sendable {
            private let lock = NSLock()
            private var seconds: Int64 = 100
            func now() -> MonotonicInstant {
                lock.withLock { MonotonicInstant(.seconds(seconds)) }
            }
            func setSeconds(_ value: Int64) {
                lock.withLock { seconds = value }
            }
        }
        let clock = TestClock()

        let session = PhoneCameraSession(
            camera: camera,
            transport: transport,
            timing: PhoneCameraSession.TimingPolicy(
                commandTimeout: .seconds(2),
                keepaliveInterval: .milliseconds(25),
                staleStatusTimeout: .seconds(30),
                stalePreviewTimeout: .seconds(4),
                reconnectDelays: []
            ),
            now: { clock.now() },
            sleep: { duration in try await Task.sleep(for: duration) },
            logStore: nil
        )

        transport.onServerReceive = { data, deliverToClient in
            var dec = PhoneCameraFrameDecoder()
            guard let frames = try? dec.append(data) else { return }
            for frame in frames {
                if case .controlJSON(let payload) = frame,
                   let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
                {
                    switch cmd {
                    case .hello:
                        let welcome = PhoneCameraEvent.welcome(
                            protocolVersion: Int(PhoneCameraProtocol.protocolVersion),
                            status: PhoneCameraStatus(
                                nodeID: nodeID,
                                deviceName: "iPhone Cam",
                                modelName: "iPhone18,2",
                                osVersion: "iOS 26.0",
                                isRecording: true,
                                isPreviewStreaming: true,
                                platform: .ios,
                                isAudioAvailable: true
                            )
                        )
                        if let encoded = try? PhoneCameraFrameCodec.encodeEvent(welcome) {
                            deliverToClient(encoded)
                        }
                    case .startPreview(let reqID, _, _, _):
                        let reply = PhoneCameraEvent.commandReply(
                            requestID: reqID,
                            command: "startPreview",
                            accepted: true,
                            errorCode: nil,
                            message: nil,
                            status: nil
                        )
                        if let encoded = try? PhoneCameraFrameCodec.encodeEvent(reply) {
                            deliverToClient(encoded)
                        }
                    default:
                        break
                    }
                }
            }
        }

        await session.connect()
        #expect(session.linkStatus.isConnected)

        session.setLivePreviewActive(true)
        let frame = PhonePreviewFrame(sequence: 1, width: 320, height: 180, codec: .jpeg, data: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        let encodedPreview = try PhoneCameraFrameCodec.encodePreview(frame)
        transport.onDataCallback?(encodedPreview)

        #expect(session.previewState == .streaming)
        #expect(session.latestPreviewJPEG != nil)

        // Advance monotonic clock past stalePreviewTimeout while control telemetry keeps flowing.
        clock.setSeconds(106)
        let freshStatus = PhoneCameraEvent.status(
            PhoneCameraStatus(
                nodeID: nodeID,
                deviceName: "iPhone Cam",
                modelName: "iPhone18,2",
                osVersion: "iOS 26.0",
                isRecording: false,
                audioLeftDBFS: -12.0,
                audioRightDBFS: -12.0,
                isPreviewStreaming: true,
                platform: .ios,
                isAudioAvailable: false,
                recordingAlert: "Recording stopped early (Disk full). Partial file saved cleanly."
            )
        )
        let encodedStatus = try PhoneCameraFrameCodec.encodeEvent(freshStatus)
        transport.onDataCallback?(encodedStatus)

        // Wait for keepalive loop tick to expire the frozen preview.
        for _ in 0..<40 where session.previewState == .streaming {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(session.previewState == .waitingForKeyframe)
        #expect(session.latestPreviewJPEG == nil)
        #expect(session.isAudioAvailable == false)
        #expect(session.audioLevels == nil)
        #expect(session.recordingAlert == "Recording stopped early (Disk full). Partial file saved cleanly.")

        // Clearing the recording alert on the node also clears the matching lastError on the controller.
        let clearedStatus = PhoneCameraEvent.status(
            PhoneCameraStatus(
                nodeID: nodeID,
                deviceName: "iPhone Cam",
                modelName: "iPhone18,2",
                osVersion: "iOS 26.0",
                isRecording: false,
                isPreviewStreaming: false,
                platform: .ios,
                isAudioAvailable: false,
                recordingAlert: nil
            )
        )
        transport.onDataCallback?(try PhoneCameraFrameCodec.encodeEvent(clearedStatus))
        #expect(session.recordingAlert == nil)
        #expect(session.lastError == nil)

        // Revoking an authenticated session transitions linkStatus to .disconnected and resets recording to .unknown.
        let revokeEvent = PhoneCameraEvent.error(code: "unauthorized", message: "Passcode changed on Camera Node.")
        transport.onDataCallback?(try PhoneCameraFrameCodec.encodeEvent(revokeEvent))
        #expect(session.linkStatus == .disconnected)
        #expect(session.telemetry.recording == .unknown)

        session.disconnect()
    }
}
