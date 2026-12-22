import Foundation
#if canImport(Network)
import Network
#endif

#if canImport(Network)
/// Real `Network.framework` implementation of `PhoneCameraTransport` using `NWBrowser` for
/// Bonjour `_stagecam._tcp` discovery and `NWConnection` for local-LAN TCP sessions.
@MainActor
public final class PhoneCameraAppleTransport: PhoneCameraTransport {
    private let queue = DispatchQueue(label: "com.littledoginds.stagecam.phone-client", qos: .userInitiated)
    private var browser: NWBrowser?
    private var browseContinuation: AsyncStream<PhoneCameraDiscoveryEvent>.Continuation?

    public init() {}

    public func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> {
        stopBonjourBrowse()
        return AsyncStream { continuation in
            self.browseContinuation = continuation
            let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
                type: PhoneCameraProtocol.serviceType,
                domain: nil
            )
            let params = NWParameters()
            params.includePeerToPeer = false
            let browser = NWBrowser(for: descriptor, using: params)
            self.browser = browser

            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .failed(let error):
                        self.browseContinuation?.yield(.unavailable(error.localizedDescription))
                    case .waiting(let error):
                        self.browseContinuation?.yield(.unavailable(error.localizedDescription))
                    default:
                        break
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self] _, changes in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    for change in changes {
                        switch change {
                        case .added(let result):
                            if let node = Self.parseNode(from: result) {
                                self.browseContinuation?.yield(.discovered(node))
                            }
                        case .changed(old: _, new: let result, flags: _):
                            if let node = Self.parseNode(from: result) {
                                self.browseContinuation?.yield(.discovered(node))
                            }
                        case .removed(let result):
                            if case .service(let name, _, _, _) = result.endpoint {
                                self.browseContinuation?.yield(.removed(serviceName: name))
                            }
                        case .identical:
                            break
                        @unknown default:
                            break
                        }
                    }
                }
            }

            continuation.onTermination = { [weak self, weak browser] _ in
                Task { @MainActor [weak self, weak browser] in
                    guard let self, let browser, self.browser === browser else { return }
                    self.stopBonjourBrowse()
                }
            }

            browser.start(queue: self.queue)
        }
    }

    public func stopBonjourBrowse() {
        browser?.cancel()
        browser = nil
        browseContinuation?.finish()
        browseContinuation = nil
    }

    public func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        guard port > 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw PhoneCameraTransportError.invalidPort(port)
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: nwPort)
        return try await openConnection(
            endpoint: endpoint,
            fallbackHost: host,
            fallbackPort: port,
            onData: onData,
            onDisconnect: onDisconnect
        )
    }

    public func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let endpoint = NWEndpoint.service(
            name: bonjourServiceName,
            type: PhoneCameraProtocol.serviceType,
            domain: "local.",
            interface: nil
        )
        return try await openConnection(
            endpoint: endpoint,
            fallbackHost: bonjourServiceName,
            fallbackPort: PhoneCameraProtocol.defaultPort,
            onData: onData,
            onDisconnect: onDisconnect
        )
    }

    private func openConnection(
        endpoint: NWEndpoint,
        fallbackHost: String,
        fallbackPort: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3
        tcpOptions.connectionTimeout = 5

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = false
        let connection = NWConnection(to: endpoint, using: params)
        let queue = self.queue

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<any PhoneCameraConnectionHandle, any Error>) in
                let resumeBox = OnceFlag()

                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        guard resumeBox.claim() else { return }
                        let resolved = Self.extractHostPort(
                            from: connection.currentPath?.remoteEndpoint,
                            fallbackHost: fallbackHost,
                            fallbackPort: fallbackPort
                        )
                        Task { @MainActor in
                            let handle = NWPhoneCameraConnectionHandle(
                                connection: connection,
                                queue: queue,
                                resolvedHost: resolved.host,
                                resolvedPort: resolved.port,
                                onData: onData,
                                onDisconnect: onDisconnect
                            )
                            handle.startReceiveLoop()
                            continuation.resume(returning: handle)
                        }
                    case .failed(let error):
                        if resumeBox.claim() {
                            connection.cancel()
                            continuation.resume(throwing: PhoneCameraTransportError.connectionFailed(error.localizedDescription))
                        }
                    case .waiting(let error):
                        if resumeBox.claim() {
                            connection.cancel()
                            continuation.resume(throwing: PhoneCameraTransportError.connectionFailed(error.localizedDescription))
                        }
                    case .cancelled:
                        if resumeBox.claim() {
                            continuation.resume(throwing: CancellationError())
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private static func parseNode(from result: NWBrowser.Result) -> PhoneCameraDiscoveredNode? {
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        var nodeID: UUID?
        var modelName = "Camera Node"
        var port: UInt16?
        var displayName = name
        var platform: PhoneNodePlatform?
        if case .bonjour(let txt) = result.metadata {
            if let idStr = txt["nodeID"] {
                nodeID = UUID(uuidString: idStr)
            }
            if let model = txt["model"], !model.isEmpty {
                modelName = model
            }
            if let portStr = txt["port"], let parsedPort = UInt16(portStr) {
                port = parsedPort
            }
            if let friendly = txt["name"], !friendly.isEmpty {
                displayName = friendly
            }
            if let rawPlatform = txt["platform"]?.lowercased(), !rawPlatform.isEmpty {
                platform = PhoneNodePlatform(rawValue: rawPlatform) ?? .unknown
            }
        }
        return PhoneCameraDiscoveredNode(
            serviceName: name,
            displayName: displayName,
            nodeID: nodeID,
            host: nil,
            port: port,
            modelName: modelName,
            platform: platform
        )
    }

    nonisolated fileprivate static func extractHostPort(
        from endpoint: NWEndpoint?,
        fallbackHost: String,
        fallbackPort: UInt16
    ) -> (host: String, port: UInt16) {
        guard case .hostPort(let host, let port) = endpoint else {
            return (fallbackHost, fallbackPort)
        }
        let hostString: String = switch host {
        case .ipv4(let addr):
            Self.stripInterfaceZone("\(addr)")
        case .ipv6(let addr):
            Self.stripInterfaceZone("\(addr)")
        case .name(let hostname, _):
            hostname
        @unknown default:
            fallbackHost
        }
        return (hostString, port.rawValue)
    }

    nonisolated private static func stripInterfaceZone(_ value: String) -> String {
        if let pct = value.firstIndex(of: "%") {
            return String(value[..<pct])
        }
        return value
    }
}

@MainActor
private final class NWPhoneCameraConnectionHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    private(set) var isClosed = false

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onData: @MainActor (Data) -> Void
    private let onDisconnect: @MainActor (String?) -> Void
    private var disconnectNotified = false

    init(
        connection: NWConnection,
        queue: DispatchQueue,
        resolvedHost: String,
        resolvedPort: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.resolvedHost = resolvedHost
        self.resolvedPort = resolvedPort
        self.onData = onData
        self.onDisconnect = onDisconnect

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed(let error):
                Task { @MainActor [weak self] in
                    self?.handleRemoteDisconnect(reason: error.localizedDescription)
                }
            case .cancelled:
                Task { @MainActor [weak self] in
                    self?.handleRemoteDisconnect(reason: nil)
                }
            default:
                break
            }
        }
    }

    func startReceiveLoop() {
        receiveNext()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                if let data, !data.isEmpty {
                    self.onData(data)
                }
                if let error {
                    self.handleRemoteDisconnect(reason: error.localizedDescription)
                    return
                }
                if isComplete {
                    self.handleRemoteDisconnect(reason: "Peer closed connection")
                    return
                }
                self.receiveNext()
            }
        }
    }

    func send(_ data: Data) async throws {
        guard !isClosed else {
            throw PhoneCameraTransportError.connectionClosed
        }
        let conn = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: PhoneCameraTransportError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    /// Hard safety rule: closing the TCP connection NEVER transmits `stopRecording`.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        disconnectNotified = true
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func handleRemoteDisconnect(reason: String?) {
        guard !isClosed, !disconnectNotified else { return }
        isClosed = true
        disconnectNotified = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        onDisconnect(reason)
    }
}

/// Real `Network.framework` TCP listener advertising `_stagecam._tcp` via Bonjour for iPhone Camera Node mode.
@MainActor
public final class PhoneCameraAppleServerTransport: PhoneCameraServerTransport {
    private let queue = DispatchQueue(label: "com.littledoginds.stagecam.phone-server", qos: .userInitiated)
    private var listener: NWListener?
    public private(set) var listeningPort: UInt16?

    public init() {}

    public func startListening(
        preferredPort: UInt16?,
        bonjourServiceName: String,
        txtRecord: [String: String],
        onStateChange: @escaping @MainActor (PhoneCameraListenerState) -> Void,
        onClientConnected: @escaping @MainActor (
            any PhoneCameraServerClientHandle,
            @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
        ) -> Void
    ) throws -> UInt16 {
        stopListening()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5
        tcpOptions.keepaliveInterval = 2
        tcpOptions.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.includePeerToPeer = false
        params.allowLocalEndpointReuse = true

        let createdListener: NWListener
        if let preferredPort, preferredPort > 0, let nwPort = NWEndpoint.Port(rawValue: preferredPort) {
            do {
                createdListener = try NWListener(using: params, on: nwPort)
            } catch {
                // Fall back to an ephemeral port if the preferred port is already bound.
                createdListener = try NWListener(using: params)
            }
        } else {
            createdListener = try NWListener(using: params)
        }

        var txt = NWTXTRecord()
        for (key, value) in txtRecord {
            txt[key] = value
        }
        createdListener.service = NWListener.Service(
            name: bonjourServiceName,
            type: PhoneCameraProtocol.serviceType,
            domain: nil,
            txtRecord: txt
        )

        createdListener.newConnectionHandler = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            let queue = self.queue
            Task { @MainActor in
                let client = NWPhoneCameraServerClientHandle(connection: connection, queue: queue)
                onClientConnected(client) { onData, onClose in
                    client.start(onData: onData, onClose: onClose)
                }
            }
        }

        createdListener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, self.listener === createdListener else { return }
                switch state {
                case .ready:
                    if let actual = createdListener.port?.rawValue {
                        self.listeningPort = actual
                        onStateChange(.ready(port: actual))
                    }
                case .failed(let error):
                    self.stopListening()
                    onStateChange(.failed(error.localizedDescription))
                case .waiting(let error):
                    onStateChange(.failed("Listener waiting: \(error.localizedDescription)"))
                default:
                    break
                }
            }
        }

        createdListener.start(queue: queue)
        self.listener = createdListener
        let bound = createdListener.port?.rawValue ?? preferredPort ?? PhoneCameraProtocol.defaultPort
        self.listeningPort = bound
        return bound
    }

    public func stopListening() {
        listener?.newConnectionHandler = nil
        listener?.stateUpdateHandler = nil
        listener?.cancel()
        listener = nil
        listeningPort = nil
    }
}

@MainActor
private final class NWPhoneCameraServerClientHandle: PhoneCameraServerClientHandle {
    let clientID = UUID()
    let remoteDescription: String
    private(set) var isClosed = false

    private let connection: NWConnection
    private let queue: DispatchQueue
    private var onData: (@MainActor (Data) -> Void)?
    private var onClose: (@MainActor () -> Void)?

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        let resolved = PhoneCameraAppleTransport.extractHostPort(
            from: connection.endpoint,
            fallbackHost: "controller",
            fallbackPort: 0
        )
        self.remoteDescription = resolved.port > 0 ? "\(resolved.host):\(resolved.port)" : resolved.host
    }

    func start(
        onData: @escaping @MainActor (Data) -> Void,
        onClose: @escaping @MainActor () -> Void
    ) {
        self.onData = onData
        self.onClose = onClose
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor [weak self] in
                    self?.markClosed()
                }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosed else { return }
                if let data, !data.isEmpty {
                    self.onData?(data)
                }
                if error != nil || isComplete {
                    self.markClosed()
                    return
                }
                self.receiveNext()
            }
        }
    }

    func send(_ data: Data) async throws {
        guard !isClosed else {
            throw PhoneCameraTransportError.connectionClosed
        }
        let conn = connection
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: PhoneCameraTransportError.connectionFailed(error.localizedDescription))
                } else {
                    continuation.resume(returning: ())
                }
            })
        }
    }

    func close() {
        markClosed()
    }

    private func markClosed() {
        guard !isClosed else { return }
        isClosed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let callback = onClose
        onClose = nil
        onData = nil
        callback?()
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}
#endif
