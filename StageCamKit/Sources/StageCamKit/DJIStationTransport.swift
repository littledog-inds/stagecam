import Foundation
import OpenCineCore
import OpenCineDJI
#if os(iOS)
import OpenCineDJIApple
#endif

/// Platform-neutral representation of a DJI camera seen in a BLE scan.
public struct DJIDiscoveredCamera: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let modelName: String
    public let modelId: Int?

    public init(id: UUID, name: String, modelName: String, modelId: Int?) {
        self.id = id
        self.name = name
        self.modelName = modelName
        self.modelId = modelId
    }
}

/// Events yielded by a DJI BLE scan, including Bluetooth-off or permission failures.
public enum DJIBLEScanEvent: Equatable, Sendable {
    case discovered(DJIDiscoveredCamera)
    case unavailable(String)
}

/// Outcome of BLE station commissioning, carrying the camera's `07/07` identity, verified IP,
/// and any permanent post-join LAN failure encountered after BLE join already succeeded.
public struct DJICommissionResult: Equatable, Sendable {
    public let verifiedHost: String?
    public let stationIdentity: Data
    public let postJoinLANError: DJIStationError?

    public init(
        verifiedHost: String?,
        stationIdentity: Data,
        postJoinLANError: DJIStationError? = nil
    ) {
        self.verifiedHost = verifiedHost
        self.stationIdentity = stationIdentity
        self.postJoinLANError = postJoinLANError
    }
}

/// Raw datalink ingress counters for computing live Wi-Fi health and throughput.
public struct DJIDatalinkMetrics: Equatable, Sendable {
    public var receivedDatagrams: Int
    public var receiveErrors: Int
    public var lastDatagramAge: TimeInterval?

    public init(receivedDatagrams: Int = 0, receiveErrors: Int = 0, lastDatagramAge: TimeInterval? = nil) {
        self.receivedDatagrams = receivedDatagrams
        self.receiveErrors = receiveErrors
        self.lastDatagramAge = lastDatagramAge
    }
}

/// Active datalink seam for one DJI camera on the station network.
/// Implementations must NEVER send a stop-recording command inside `close()`.
@MainActor
public protocol DJIDatalinkHandle: AnyObject {
    var host: String { get }
    var commandOwner: DJICommandOwner { get }
    var isFlowHealthy: Bool { get }
    var isClosed: Bool { get }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16?
    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16?
    func metricsSnapshot() -> DJIDatalinkMetrics
    func keepalive()
    func close()
    func startLiveView(model: CameraModel)
    func recoverStalledLiveView(model: CameraModel)
    func stopLiveView(model: CameraModel)
    func setVideoCallbacks(
        onAccessUnit: (@MainActor ([UInt8]) -> Void)?,
        onDiscontinuity: (@MainActor () -> Void)?
    )
    /// Propagates exclusive media browse ownership to the underlying datalink so background
    /// UDP polling (such as OpenCine's 1 Hz `0x02/0x8E` selfie-flip GET) pauses during playback.
    func setMediaBrowsing(_ browsing: Bool)
    /// Optional read-only tap for transport-initiated outbound preview frames (`0x01/0x01`,
    /// `0x09/0xA8`, Nano live-view gate) so `ProtocolInspector` observes them without duplicating
    /// session-level `send(_:)` calls (`nil` by default for zero overhead).
    func setOutboundPreviewFrameTap(_ tap: (@MainActor (Duml.Frame, UInt16?) -> Void)?)
    /// Returns any complete initial Annex-B access units (parameter sets + IDR + immediate
    /// reference frames) captured during datalink handshake / identity verification before
    /// `adoptDatalink` attached live video callbacks.
    func consumeInitialAccessUnits() -> [[UInt8]]
    #if os(iOS)
    var mediaIngressSlot: DjiAppleMediaIngressSlot? { get }
    func setMediaFrameHandler(_ handler: (@MainActor (Duml.Frame, DjiAppleMediaIngress?) -> Void)?)
    #endif
}

public extension DJIDatalinkHandle {
    func startLiveView(model: CameraModel) {}
    func recoverStalledLiveView(model: CameraModel) { startLiveView(model: model) }
    func stopLiveView(model: CameraModel) {}
    func setVideoCallbacks(
        onAccessUnit: (@MainActor ([UInt8]) -> Void)?,
        onDiscontinuity: (@MainActor () -> Void)?
    ) {}
    func setMediaBrowsing(_ browsing: Bool) {}
    func setOutboundPreviewFrameTap(_ tap: (@MainActor (Duml.Frame, UInt16?) -> Void)?) {}
    func consumeInitialAccessUnits() -> [[UInt8]] { [] }
    #if os(iOS)
    var mediaIngressSlot: DjiAppleMediaIngressSlot? { nil }
    func setMediaFrameHandler(_ handler: (@MainActor (Duml.Frame, DjiAppleMediaIngress?) -> Void)?) {}
    #endif
}

/// Transport seam separating platform-neutral DJI session logic from CoreBluetooth/Network on iOS.
@MainActor
public protocol DJIStationTransport: AnyObject {
    func localStationAddress() -> String?
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String]
    func discoverCandidateHosts(
        excluding: Set<String>,
        budget: DJILANDiscoveryBudget?
    ) async throws -> [String]
    func probeHost(_ host: String) async -> Bool
    func probeHostOutcome(_ host: String) async -> DJILANProbeOutcome

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        budget: DJILANDiscoveryBudget?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle

    func scanBLE() -> AsyncStream<DJIBLEScanEvent>
    func stopBLEScan()

    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool
}

public extension DJIStationTransport {
    func discoverCandidateHosts(
        excluding: Set<String>,
        budget: DJILANDiscoveryBudget?
    ) async throws -> [String] {
        try await discoverCandidateHosts(excluding: excluding)
    }

    func probeHostOutcome(_ host: String) async -> DJILANProbeOutcome {
        await probeHost(host) ? .ready : .timeout
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        budget: DJILANDiscoveryBudget?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        try await openDatalink(
            host: host,
            model: model,
            expectedIdentity: expectedIdentity,
            onFrame: onFrame
        )
    }
}

public enum DJIStationError: Error, Equatable, LocalizedError {
    case noLocalStationNetwork
    case invalidHost(String)
    case cameraNotFoundOnNetwork
    case identityMismatch(String)
    case localNetworkDenied
    case unsupportedSubnet(interface: String, address: String, netmask: String)

    /// True when the failure is a permanent iPad permission or subnet configuration error
    /// (Local Network privacy denial or unsupported wide/narrow subnet) that cannot recover via
    /// transient retries or BLE commissioning.
    public var isPermanentPermissionOrSubnetError: Bool {
        switch self {
        case .localNetworkDenied, .unsupportedSubnet:
            true
        case .noLocalStationNetwork, .invalidHost, .cameraNotFoundOnNetwork, .identityMismatch:
            false
        }
    }

    /// True when the local iPad/network state should skip BLE commissioning fallback
    /// (Local Network denial, unsupported subnet, or no active LAN IPv4 route on the iPad).
    public var isPermanentLANFailure: Bool {
        switch self {
        case .localNetworkDenied, .unsupportedSubnet, .noLocalStationNetwork:
            true
        case .invalidHost, .cameraNotFoundOnNetwork, .identityMismatch:
            false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .noLocalStationNetwork:
            "This device has no active Wi-Fi or Ethernet IPv4 address on the show network."
        case .invalidHost(let host):
            "Invalid IPv4 host address: \(host)"
        case .cameraNotFoundOnNetwork:
            "Camera did not answer on the show network."
        case .identityMismatch(let host):
            "A different DJI camera answered at \(host)."
        case .localNetworkDenied:
            "Local Network access is denied. Enable Local Network access for StageCam in iPad Settings > Privacy & Security > Local Network, then try again."
        case .unsupportedSubnet(let interface, let address, let netmask):
            "Automatic discovery needs a private IPv4 subnet with at most 1,022 device addresses (\(interface) is \(address) / \(netmask))."
        }
    }
}
