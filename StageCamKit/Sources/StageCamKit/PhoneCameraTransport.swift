import Foundation

/// A StageCam Camera Node (iPhone or Android) discovered over mDNS/Bonjour (`_stagecam._tcp`) on the local show LAN.
public struct PhoneCameraDiscoveredNode: Equatable, Hashable, Identifiable, Sendable {
    public var id: String { serviceName }
    public let serviceName: String
    public let displayName: String
    public let nodeID: UUID?
    public let host: String?
    public let port: UInt16?
    public let modelName: String
    public let platform: PhoneNodePlatform?

    public init(
        serviceName: String,
        displayName: String? = nil,
        nodeID: UUID? = nil,
        host: String? = nil,
        port: UInt16? = nil,
        modelName: String = "iPhone",
        platform: PhoneNodePlatform? = nil
    ) {
        self.serviceName = serviceName
        self.displayName = displayName ?? serviceName
        self.nodeID = nodeID
        self.host = host
        self.port = port
        self.modelName = modelName
        self.platform = platform
    }
}

/// Events yielded while browsing `_stagecam._tcp` Bonjour services.
public enum PhoneCameraDiscoveryEvent: Equatable, Sendable {
    case discovered(PhoneCameraDiscoveredNode)
    case removed(serviceName: String)
    case unavailable(String)
}

/// Active controller-side TCP connection handle to one iPhone Camera Node.
/// Implementations MUST NEVER send a `stopRecording` command inside `close()`.
@MainActor
public protocol PhoneCameraConnectionHandle: AnyObject {
    var resolvedHost: String { get }
    var resolvedPort: UInt16 { get }
    var isClosed: Bool { get }

    func send(_ data: Data) async throws
    func close()
}

/// Controller-side network transport abstraction for Bonjour discovery and TCP links.
/// Allows 100% deterministic in-memory unit testing on macOS without opening sockets.
@MainActor
public protocol PhoneCameraTransport: AnyObject {
    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent>
    func stopBonjourBrowse()

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle
}

/// One connected controller client seen by the iPhone Camera Node server.
@MainActor
public protocol PhoneCameraServerClientHandle: AnyObject {
    var clientID: UUID { get }
    var remoteDescription: String { get }
    var isClosed: Bool { get }

    func send(_ data: Data) async throws
    func close()
}

/// Asynchronous lifecycle state reported by `PhoneCameraServerTransport`.
public enum PhoneCameraListenerState: Equatable, Sendable {
    case ready(port: UInt16)
    case failed(String)
}

/// Server-side TCP listener + Bonjour advertisement abstraction for `PhoneCameraServer`.
@MainActor
public protocol PhoneCameraServerTransport: AnyObject {
    var listeningPort: UInt16? { get }

    func startListening(
        preferredPort: UInt16?,
        bonjourServiceName: String,
        txtRecord: [String: String],
        onStateChange: @escaping @MainActor (PhoneCameraListenerState) -> Void,
        onClientConnected: @escaping @MainActor (
            any PhoneCameraServerClientHandle,
            @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
        ) -> Void
    ) throws -> UInt16

    func stopListening()
}

public enum PhoneCameraTransportError: Error, Equatable, LocalizedError, Sendable {
    case invalidHost(String)
    case invalidPort(UInt16)
    case connectionClosed
    case connectionFailed(String)
    case listenerFailed(String)
    case transportUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidHost(let host):
            "Invalid iPhone node host address: \(host)"
        case .invalidPort(let port):
            "Invalid TCP port: \(port)"
        case .connectionClosed:
            "Connection to iPhone camera node is closed."
        case .connectionFailed(let reason):
            "Could not connect to iPhone camera node: \(reason)"
        case .listenerFailed(let reason):
            "Could not start iPhone camera LAN listener: \(reason)"
        case .transportUnavailable:
            "Network transport is unavailable on this platform."
        }
    }
}
