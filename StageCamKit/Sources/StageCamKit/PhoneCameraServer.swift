import Foundation
import Observation
import OpenCineCore

/// Errors returned by an iPhone Camera Node's local capture backend.
public struct PhoneCameraBackendError: Error, Equatable, LocalizedError, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// Capture backend interface driven by `PhoneCameraServer` (`PhoneCameraRecorder` on iOS; mocked in tests).
@MainActor
public protocol PhoneCameraNodeBackend: AnyObject {
    var isRecordingTransitionInFlight: Bool { get }
    func currentStatus(serverPort: UInt16) -> PhoneCameraStatus
    func startRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError>
    func startRecording(takeContext: PhoneNodeTakeContext?) async -> Result<PhoneCameraStatus, PhoneCameraBackendError>
    func stopRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError>
    func stopRecording(clockObservation: PhoneClockObservation?) async -> Result<PhoneCameraStatus, PhoneCameraBackendError>
    func selectLens(_ lens: PhoneCameraLens) async -> Result<PhoneCameraStatus, PhoneCameraBackendError>
    func setFormat(resolution: PresetResolution, frameRate: Int) async -> Result<PhoneCameraStatus, PhoneCameraBackendError>
    func setPreviewStreaming(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double)
    func applyTakeContext(_ takeContext: PhoneNodeTakeContext, cues: [PhoneNodeCuePayload], expectedTakeID: UUID?)
    func recordLiveCue(_ cue: PhoneNodeCuePayload, expectedTakeID: UUID?)
    func recordClockSyncObservation(_ observation: PhoneClockObservation, expectedTakeID: UUID?)
}

public extension PhoneCameraNodeBackend {
    var isRecordingTransitionInFlight: Bool { false }

    func startRecording(takeContext: PhoneNodeTakeContext?) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        await startRecording()
    }

    func stopRecording(clockObservation: PhoneClockObservation?) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        await stopRecording()
    }

    func applyTakeContext(_ takeContext: PhoneNodeTakeContext, cues: [PhoneNodeCuePayload], expectedTakeID: UUID?) {}
    func recordLiveCue(_ cue: PhoneNodeCuePayload, expectedTakeID: UUID?) {}
    func recordClockSyncObservation(_ observation: PhoneClockObservation, expectedTakeID: UUID?) {}
}

/// Local-LAN TCP control and telemetry server running inside iPhone Camera Node mode.
///
/// Hard safety guarantees:
/// - Client disconnects or server stop/restart NEVER call `backend.stopRecording()`.
/// - `startRecording` and `stopRecording` are strictly separate idempotent commands — never toggles.
/// - Reconnecting controllers receive an immediate `welcome(status:)` carrying the true live
///   recording state so mid-take reconnections re-sync seamlessly.
/// - Optional shared `authToken` is validated via constant-time comparison before any command runs.
@MainActor
@Observable
public final class PhoneCameraServer {
    public private(set) var isRunning = false
    public private(set) var isListenerReady = false
    public private(set) var listeningPort: UInt16 = PhoneCameraProtocol.defaultPort
    public private(set) var bonjourServiceName: String = ""
    public private(set) var connectedClientCount: Int = 0
    public private(set) var connectedControllerNames: [String] = []
    public private(set) var lastError: String?

    private final class ClientContext {
        let handle: any PhoneCameraServerClientHandle
        var decoder = PhoneCameraFrameDecoder()
        var isAuthenticated = false
        var controllerName: String?
        var wantsPreview = false
        var previewMaxFPS = 5
        var previewMaxWidth = 640
        var previewJPEGQuality = 0.45
        var isSendingPreview = false

        init(handle: any PhoneCameraServerClientHandle) {
            self.handle = handle
        }
    }

    @ObservationIgnored private let transport: any PhoneCameraServerTransport
    @ObservationIgnored private let backend: any PhoneCameraNodeBackend
    @ObservationIgnored private let authTokenResultProvider: @MainActor () -> Result<String?, any Error>
    @ObservationIgnored private let telemetryInterval: Duration
    @ObservationIgnored private let retryDelays: [Duration]
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var clients: [UUID: ClientContext] = [:]
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored private var listenerRetryTask: Task<Void, Never>?
    @ObservationIgnored private var listenerGeneration: UInt64 = 0
    @ObservationIgnored private var lastPreferredPort: UInt16 = PhoneCameraProtocol.defaultPort
    @ObservationIgnored private var lastServiceName: String?

    public init(
        transport: any PhoneCameraServerTransport,
        backend: any PhoneCameraNodeBackend,
        authTokenProvider: @escaping @MainActor () -> String? = { nil },
        authTokenResultProvider: (@MainActor () -> Result<String?, any Error>)? = nil,
        telemetryInterval: Duration = .seconds(1),
        retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8)],
        // Named Sendable function default for Swift 6.2 cross-module compatibility.
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:)
    ) {
        self.transport = transport
        self.backend = backend
        self.authTokenResultProvider = authTokenResultProvider ?? { .success(authTokenProvider()) }
        self.telemetryInterval = telemetryInterval
        self.retryDelays = retryDelays
        self.sleep = sleep
    }

    /// Re-opens the TCP/Bonjour listener when the app returns to the foreground or after a
    /// socket reclamation, without interrupting an active recording or tearing down a healthy listener.
    @discardableResult
    public func ensureListening(
        preferredPort: UInt16? = nil,
        serviceName: String? = nil
    ) -> Bool {
        if isRunning && isListenerReady {
            return true
        }
        return start(
            preferredPort: preferredPort ?? lastPreferredPort,
            serviceName: serviceName ?? lastServiceName
        )
    }

    /// Revokes all currently authenticated controller connections (e.g. after a passcode change)
    /// WITHOUT EVER stopping an active recording.
    public func revokeAuthenticatedClients(reason: String = "Passcode changed on Camera Node.") {
        let authedClients = clients.values.filter(\.isAuthenticated)
        guard !authedClients.isEmpty else { return }
        for ctx in authedClients {
            ctx.isAuthenticated = false
            ctx.wantsPreview = false
            let handle = ctx.handle
            clients.removeValue(forKey: handle.clientID)
            if !handle.isClosed,
               let encoded = try? PhoneCameraFrameCodec.encodeEvent(.error(code: "unauthorized", message: reason))
            {
                Task { @MainActor in
                    try? await handle.send(encoded)
                    handle.close()
                }
            } else {
                handle.close()
            }
        }
        refreshConnectedSummary()
        recomputePreviewDemand()
        SessionLogStore.shared.append("phoneServer", "revoked \(authedClients.count) authenticated client(s): \(reason)")
    }

    @discardableResult
    public func start(
        preferredPort: UInt16 = PhoneCameraProtocol.defaultPort,
        serviceName: String? = nil
    ) -> Bool {
        lastPreferredPort = preferredPort
        lastServiceName = serviceName
        stop()
        return startListeningInternal(preferredPort: preferredPort, serviceName: serviceName, attempt: 0)
    }

    @discardableResult
    private func startListeningInternal(
        preferredPort: UInt16,
        serviceName: String?,
        attempt: Int
    ) -> Bool {
        listenerRetryTask?.cancel()
        listenerRetryTask = nil
        listenerGeneration &+= 1
        let myGen = listenerGeneration
        let initialStatus = backend.currentStatus(serverPort: preferredPort)
        let resolvedName = (serviceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? serviceName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : initialStatus.deviceName
        let txt: [String: String] = [
            "v": "\(PhoneCameraProtocol.protocolVersion)",
            "nodeID": initialStatus.nodeID.uuidString,
            "name": resolvedName,
            "model": initialStatus.modelName,
            "port": "\(preferredPort)",
            "platform": (initialStatus.platform ?? .ios).rawValue,
        ]
        do {
            let port = try transport.startListening(
                preferredPort: preferredPort,
                bonjourServiceName: resolvedName,
                txtRecord: txt,
                onStateChange: { [weak self] state in
                    guard let self, self.listenerGeneration == myGen else { return }
                    switch state {
                    case .ready(let actualPort):
                        self.listeningPort = actualPort
                        self.isListenerReady = true
                        self.isRunning = true
                        self.lastError = nil
                        self.listenerRetryTask?.cancel()
                        self.listenerRetryTask = nil
                        if self.telemetryTask == nil {
                            self.startTelemetryLoop()
                        }
                        SessionLogStore.shared.append("phoneServer", "ready service=\(resolvedName) port=\(actualPort)")
                    case .failed(let message):
                        self.isListenerReady = false
                        self.isRunning = false
                        self.lastError = message
                        self.telemetryTask?.cancel()
                        self.telemetryTask = nil
                        SessionLogStore.shared.append("phoneServer", "listener failed: \(message)")
                        self.scheduleListenerRetry(
                            preferredPort: preferredPort,
                            serviceName: serviceName,
                            nextAttempt: attempt,
                            generation: myGen
                        )
                    }
                },
                onClientConnected: { [weak self] handle, attach in
                    guard let self else {
                        handle.close()
                        return
                    }
                    self.acceptClient(handle, attach: attach)
                }
            )
            listeningPort = port
            bonjourServiceName = resolvedName
            isRunning = true
            lastError = nil
            startTelemetryLoop()
            SessionLogStore.shared.append("phoneServer", "listening service=\(resolvedName) port=\(port)")
            return true
        } catch {
            lastError = error.localizedDescription
            isRunning = false
            isListenerReady = false
            SessionLogStore.shared.append("phoneServer", "start failed: \(error.localizedDescription)")
            scheduleListenerRetry(
                preferredPort: preferredPort,
                serviceName: serviceName,
                nextAttempt: attempt,
                generation: myGen
            )
            return false
        }
    }

    private func scheduleListenerRetry(
        preferredPort: UInt16,
        serviceName: String?,
        nextAttempt: Int,
        generation myGen: UInt64
    ) {
        guard nextAttempt < retryDelays.count else { return }
        let delay = retryDelays[nextAttempt]
        listenerRetryTask?.cancel()
        listenerRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, self.listenerGeneration == myGen else { return }
            guard !self.isRunning || !self.isListenerReady else { return }
            SessionLogStore.shared.append("phoneServer", "retrying listener attempt=\(nextAttempt + 1)/\(self.retryDelays.count)")
            _ = self.startListeningInternal(
                preferredPort: preferredPort,
                serviceName: serviceName,
                attempt: nextAttempt + 1
            )
        }
    }

    /// Stops listening and closes active controller links WITHOUT EVER stopping an active recording.
    public func stop() {
        listenerGeneration &+= 1
        listenerRetryTask?.cancel()
        listenerRetryTask = nil
        telemetryTask?.cancel()
        telemetryTask = nil
        let activeClients = Array(clients.values)
        clients.removeAll()
        for ctx in activeClients {
            ctx.handle.close()
        }
        transport.stopListening()
        isRunning = false
        isListenerReady = false
        refreshConnectedSummary()
        backend.setPreviewStreaming(enabled: false, maxFPS: 0, maxWidth: 0, jpegQuality: 0.45)
    }

    /// Pushes a fresh telemetry snapshot to every authenticated controller immediately.
    public func broadcastStatus(_ status: PhoneCameraStatus? = nil) {
        let snapshot = status ?? backend.currentStatus(serverPort: currentPort)
        guard let encoded = try? PhoneCameraFrameCodec.encodeEvent(.status(snapshot)) else { return }
        for ctx in clients.values where ctx.isAuthenticated && !ctx.handle.isClosed {
            let handle = ctx.handle
            Task { @MainActor in
                try? await handle.send(encoded)
            }
        }
    }

    /// Pushes one low-bitrate preview frame to authenticated clients that requested preview,
    /// dropping frames per-client whenever a previous send is still in flight so preview never
    /// creates backpressure or touches recording stability.
    public func broadcastPreviewFrame(_ frame: PhonePreviewFrame) {
        let targets = clients.values.filter { $0.isAuthenticated && $0.wantsPreview && !$0.isSendingPreview && !$0.handle.isClosed }
        guard !targets.isEmpty else { return }
        guard let encoded = try? PhoneCameraFrameCodec.encodePreview(frame) else { return }
        for ctx in targets {
            ctx.isSendingPreview = true
            let handle = ctx.handle
            Task { @MainActor [weak ctx] in
                defer { ctx?.isSendingPreview = false }
                try? await handle.send(encoded)
            }
        }
    }

    // MARK: - Private helpers

    private var currentPort: UInt16 {
        if let actual = transport.listeningPort, actual > 0 {
            if actual != listeningPort {
                listeningPort = actual
            }
            return actual
        }
        return listeningPort
    }

    private func acceptClient(
        _ handle: any PhoneCameraServerClientHandle,
        attach: (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
    ) {
        let context = ClientContext(handle: handle)
        clients[handle.clientID] = context
        refreshConnectedSummary()

        attach(
            { [weak self, weak context] chunk in
                guard let self, let context else { return }
                self.handleInboundChunk(chunk, from: context)
            },
            { [weak self, id = handle.clientID] in
                guard let self else { return }
                // Hard safety rule: client disconnect NEVER stops recording on the iPhone node.
                self.clients.removeValue(forKey: id)
                self.refreshConnectedSummary()
                self.recomputePreviewDemand()
            }
        )
    }

    private func handleInboundChunk(_ chunk: Data, from context: ClientContext) {
        let wireFrames: [PhoneCameraWireFrame]
        do {
            wireFrames = try context.decoder.append(chunk)
        } catch {
            sendEvent(.error(code: "framing_error", message: error.localizedDescription), to: context)
            context.handle.close()
            clients.removeValue(forKey: context.handle.clientID)
            refreshConnectedSummary()
            recomputePreviewDemand()
            return
        }

        for frame in wireFrames {
            guard case .controlJSON(let payload) = frame else { continue }
            let command: PhoneCameraCommand
            do {
                command = try PhoneCameraFrameCodec.decodeCommand(payload)
            } catch {
                sendEvent(.error(code: "decode_error", message: error.localizedDescription), to: context)
                continue
            }
            Task { @MainActor [weak self, weak context] in
                guard let self, let context, !context.handle.isClosed else { return }
                await self.handleCommand(command, from: context)
            }
        }
    }

    private func handleCommand(_ command: PhoneCameraCommand, from context: ClientContext) async {
        switch command {
        case let .probeIdentity(requestID):
            let status = backend.currentStatus(serverPort: currentPort)
            sendEvent(
                .identity(
                    requestID: requestID,
                    nodeID: status.nodeID,
                    deviceName: status.deviceName,
                    protocolVersion: Int(PhoneCameraProtocol.protocolVersion)
                ),
                to: context
            )

        case let .hello(protocolVersion, _, controllerName, authToken):
            guard protocolVersion == Int(PhoneCameraProtocol.protocolVersion) else {
                await sendEventNow(
                    .error(
                        code: "unsupported_version",
                        message: "Unsupported protocol version \(protocolVersion)."
                    ),
                    to: context
                )
                context.handle.close()
                clients.removeValue(forKey: context.handle.clientID)
                refreshConnectedSummary()
                return
            }
            let expectedToken: String?
            switch authTokenResultProvider() {
            case .success(let value):
                expectedToken = value
            case .failure(let error):
                SessionLogStore.shared.append(
                    "phoneServer",
                    "auth rejected: Keychain read failed (\(error.localizedDescription))",
                    severity: .warning
                )
                await sendEventNow(
                    .error(
                        code: "auth_unavailable",
                        message: "Passcode verification failed (Keychain unavailable)."
                    ),
                    to: context
                )
                context.handle.close()
                clients.removeValue(forKey: context.handle.clientID)
                refreshConnectedSummary()
                return
            }
            guard PhoneCameraAuth.tokensMatch(expected: expectedToken, provided: authToken) else {
                await sendEventNow(
                    .error(
                        code: "unauthorized",
                        message: "Passcode rejected by iPhone camera node."
                    ),
                    to: context
                )
                context.handle.close()
                clients.removeValue(forKey: context.handle.clientID)
                refreshConnectedSummary()
                return
            }
            context.isAuthenticated = true
            context.controllerName = controllerName.isEmpty ? context.handle.remoteDescription : controllerName
            refreshConnectedSummary()
            let status = backend.currentStatus(serverPort: currentPort)
            sendEvent(.welcome(protocolVersion: Int(PhoneCameraProtocol.protocolVersion), status: status), to: context)

        case let .ping(timestampMs):
            guard context.isAuthenticated else {
                sendEvent(.error(code: "unauthenticated", message: "Send hello before ping."), to: context)
                return
            }
            let nodeNowMs = Int64(Date().timeIntervalSince1970 * 1000)
            sendEvent(
                .pong(
                    timestampMs: timestampMs,
                    nodeReceiveTimestampMs: nodeNowMs,
                    nodeTransmitTimestampMs: nodeNowMs
                ),
                to: context
            )

        case let .identifyStatus(requestID):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            let status = backend.currentStatus(serverPort: currentPort)
            sendEvent(
                .commandReply(
                    requestID: requestID,
                    command: command.commandName,
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: status
                ),
                to: context
            )

        case let .startRecording(requestID, requireStopped, takeContext):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            if backend.isRecordingTransitionInFlight {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "busy",
                        message: "Recording transition in progress.",
                        status: backend.currentStatus(serverPort: currentPort)
                    ),
                    to: context
                )
                return
            }
            // Explicit START — never toggles/stops an already active recording.
            // Capability tests pass `requireStopped = true` so they never hijack a live operator take.
            let current = backend.currentStatus(serverPort: currentPort)
            if current.isRecording {
                if requireStopped {
                    sendEvent(
                        .commandReply(
                            requestID: requestID,
                            command: command.commandName,
                            accepted: false,
                            errorCode: "already_recording",
                            message: "Camera is already recording.",
                            status: current
                        ),
                        to: context
                    )
                } else {
                    // Already-recording Start stays strictly idempotent (never overwrites live take
                    // identity; controller reconciliation uses `syncTakeContext` bound to `expectedTakeID`).
                    sendEvent(
                        .commandReply(
                            requestID: requestID,
                            command: command.commandName,
                            accepted: true,
                            errorCode: nil,
                            message: "Already recording.",
                            status: current
                        ),
                        to: context
                    )
                }
                return
            }
            switch await backend.startRecording(takeContext: takeContext) {
            case .success(let updated):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: true,
                        errorCode: nil,
                        message: nil,
                        status: updated
                    ),
                    to: context
                )
                broadcastStatus(updated)
            case .failure(let err):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: err.code,
                        message: err.message,
                        status: backend.currentStatus(serverPort: currentPort)
                    ),
                    to: context
                )
            }

        case let .stopRecording(requestID, expectedTakeID, clockObservation):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            if backend.isRecordingTransitionInFlight {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "busy",
                        message: "Recording transition in progress.",
                        status: backend.currentStatus(serverPort: currentPort)
                    ),
                    to: context
                )
                return
            }
            // Explicit idempotent STOP — never toggles/starts when already stopped, and verifies
            // `expectedTakeID` when supplied so a stale Stop can never end a newer take.
            let current = backend.currentStatus(serverPort: currentPort)
            if !current.isRecording {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: true,
                        errorCode: nil,
                        message: "Already stopped.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            if let expectedTakeID, current.activeTakeID != expectedTakeID {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "take_mismatch",
                        message: "Active take changed; refresh status before stopping.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            switch await backend.stopRecording(clockObservation: clockObservation) {
            case .success(let updated):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: true,
                        errorCode: nil,
                        message: nil,
                        status: updated
                    ),
                    to: context
                )
                broadcastStatus(updated)
            case .failure(let err):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: err.code,
                        message: err.message,
                        status: backend.currentStatus(serverPort: currentPort)
                    ),
                    to: context
                )
            }

        case let .selectLens(requestID, lens):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            let current = backend.currentStatus(serverPort: currentPort)
            if current.isRecording || backend.isRecordingTransitionInFlight {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "recording_active",
                        message: "Stop recording before switching physical lenses.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            guard current.availableLenses.contains(where: { $0.lens == lens }) else {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "lens_unavailable",
                        message: "\(lens.displayName) lens is not available on this iPhone.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            switch await backend.selectLens(lens) {
            case .success(let updated):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: true,
                        errorCode: nil,
                        message: nil,
                        status: updated
                    ),
                    to: context
                )
                broadcastStatus(updated)
            case .failure(let err):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: err.code,
                        message: err.message,
                        status: backend.currentStatus(serverPort: currentPort)
                    ),
                    to: context
                )
            }

        case let .setFormat(requestID, resolution, frameRate):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            let current = backend.currentStatus(serverPort: currentPort)
            if current.isRecording || backend.isRecordingTransitionInFlight {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "recording_active",
                        message: "Stop recording before changing video format.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            switch await backend.setFormat(resolution: resolution, frameRate: frameRate) {
            case .success(let updated):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: true,
                        errorCode: nil,
                        message: nil,
                        status: updated
                    ),
                    to: context
                )
                broadcastStatus(updated)
            case .failure(let err):
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: err.code,
                        message: err.message,
                        status: backend.currentStatus(serverPort: currentPort)
                    ),
                    to: context
                )
            }

        case let .startPreview(requestID, maxFPS, maxWidth, jpegQuality):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            context.wantsPreview = true
            context.previewMaxFPS = min(max(maxFPS, 1), 15)
            context.previewMaxWidth = min(max(maxWidth, 240), 960)
            context.previewJPEGQuality = min(max(jpegQuality, 0.2), 0.8)
            recomputePreviewDemand()
            let updated = backend.currentStatus(serverPort: currentPort)
            sendEvent(
                .commandReply(
                    requestID: requestID,
                    command: command.commandName,
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: updated
                ),
                to: context
            )

        case let .stopPreview(requestID):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            context.wantsPreview = false
            recomputePreviewDemand()
            let updated = backend.currentStatus(serverPort: currentPort)
            sendEvent(
                .commandReply(
                    requestID: requestID,
                    command: command.commandName,
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: updated
                ),
                to: context
            )

        case let .syncTakeContext(requestID, takeContext, cues, expectedTakeID):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            let current = backend.currentStatus(serverPort: currentPort)
            if let expectedTakeID, current.activeTakeID != expectedTakeID {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "take_mismatch",
                        message: "Active take changed; ignored stale take context.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            backend.applyTakeContext(takeContext, cues: cues, expectedTakeID: expectedTakeID)
            sendEvent(
                .commandReply(
                    requestID: requestID,
                    command: command.commandName,
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: backend.currentStatus(serverPort: currentPort)
                ),
                to: context
            )

        case let .recordCue(requestID, cue, expectedTakeID):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            let current = backend.currentStatus(serverPort: currentPort)
            if let expectedTakeID, current.activeTakeID != expectedTakeID {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "take_mismatch",
                        message: "Active take changed; ignored stale cue.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            backend.recordLiveCue(cue, expectedTakeID: expectedTakeID)
            sendEvent(
                .commandReply(
                    requestID: requestID,
                    command: command.commandName,
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: backend.currentStatus(serverPort: currentPort)
                ),
                to: context
            )

        case let .clockSync(requestID, observation, expectedTakeID):
            guard context.isAuthenticated else {
                sendUnauthenticatedReply(requestID: requestID, command: command.commandName, to: context)
                return
            }
            let current = backend.currentStatus(serverPort: currentPort)
            if let expectedTakeID, current.activeTakeID != expectedTakeID {
                sendEvent(
                    .commandReply(
                        requestID: requestID,
                        command: command.commandName,
                        accepted: false,
                        errorCode: "take_mismatch",
                        message: "Active take changed; ignored stale clock observation.",
                        status: current
                    ),
                    to: context
                )
                return
            }
            backend.recordClockSyncObservation(observation, expectedTakeID: expectedTakeID)
            sendEvent(
                .commandReply(
                    requestID: requestID,
                    command: command.commandName,
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: backend.currentStatus(serverPort: currentPort)
                ),
                to: context
            )
        }
    }

    private func sendUnauthenticatedReply(requestID: UUID, command: String, to context: ClientContext) {
        sendEvent(
            .commandReply(
                requestID: requestID,
                command: command,
                accepted: false,
                errorCode: "unauthenticated",
                message: "Authenticate with hello before sending commands.",
                status: nil
            ),
            to: context
        )
    }

    private func sendEvent(_ event: PhoneCameraEvent, to context: ClientContext) {
        guard !context.handle.isClosed else { return }
        guard let encoded = try? PhoneCameraFrameCodec.encodeEvent(event) else { return }
        let handle = context.handle
        Task { @MainActor in
            try? await handle.send(encoded)
        }
    }

    private func sendEventNow(_ event: PhoneCameraEvent, to context: ClientContext) async {
        guard !context.handle.isClosed else { return }
        guard let encoded = try? PhoneCameraFrameCodec.encodeEvent(event) else { return }
        try? await context.handle.send(encoded)
    }

    private func recomputePreviewDemand() {
        let previewClients = clients.values.filter { $0.isAuthenticated && $0.wantsPreview && !$0.handle.isClosed }
        if previewClients.isEmpty {
            backend.setPreviewStreaming(enabled: false, maxFPS: 0, maxWidth: 0, jpegQuality: 0.45)
        } else {
            let maxFPS = previewClients.map(\.previewMaxFPS).max() ?? 5
            let maxWidth = previewClients.map(\.previewMaxWidth).max() ?? 640
            let quality = previewClients.map(\.previewJPEGQuality).max() ?? 0.45
            backend.setPreviewStreaming(enabled: true, maxFPS: maxFPS, maxWidth: maxWidth, jpegQuality: quality)
        }
    }

    private func refreshConnectedSummary() {
        let authed = clients.values.filter { $0.isAuthenticated && !$0.handle.isClosed }
        connectedClientCount = authed.count
        connectedControllerNames = authed.compactMap(\.controllerName).sorted()
    }

    private func startTelemetryLoop() {
        telemetryTask?.cancel()
        guard telemetryInterval > .zero else { return }
        telemetryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.isRunning else { break }
                do {
                    try await self.sleep(self.telemetryInterval)
                } catch {
                    break
                }
                guard !Task.isCancelled, self.isRunning else { break }
                if self.connectedClientCount > 0 {
                    self.broadcastStatus()
                }
            }
        }
    }
}
