import Foundation
import Observation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI
#if canImport(Network)
import Network
#endif
#if os(iOS)
import NetworkExtension
import OpenCineDJIApple
#endif

// MARK: - Vendor, Route & Policy Types

/// Camera vendor SoftAP profile supported in router-free Direct Camera Wi-Fi mode.
public enum DirectSoftAPVendor: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case djiOsmo
    case insta360Luna

    public var id: String { rawValue }

    /// Default SoftAP gateway IPv4 served by the camera body.
    public var gatewayHost: String {
        switch self {
        case .djiOsmo:
            CameraSoftAP.host // "192.168.2.1"
        case .insta360Luna:
            "192.168.42.1"
        }
    }

    /// Expected IPv4 `/24` prefix assigned to the iPad/iPhone by the camera's DHCP server.
    public var subnetPrefix: String {
        switch self {
        case .djiOsmo: "192.168.2"
        case .insta360Luna: "192.168.42"
        }
    }

    public var displayName: String {
        switch self {
        case .djiOsmo: "DJI Osmo"
        case .insta360Luna: "Insta360 Luna"
        }
    }

    public var controlPortSummary: String {
        switch self {
        case .djiOsmo: "UDP 9004 + HTTP /v2"
        case .insta360Luna: "TCP 6666"
        }
    }

    /// True when the vendor SoftAP feeds directly into `MediaOffloadCoordinator` (`/v2` HTTP offload)
    /// and the DJI single-camera Inspector / live preview pipeline.
    public var supportsDJIMediaOffloadAndInspector: Bool {
        self == .djiOsmo
    }
}

/// Resolved direct SoftAP route derived from local IPv4 addresses or explicit vendor fallback.
public struct DirectSoftAPRoute: Equatable, Hashable, Sendable {
    public let vendor: DirectSoftAPVendor
    public let gatewayHost: String
    public let localIPv4: String?

    public init(vendor: DirectSoftAPVendor, gatewayHost: String, localIPv4: String?) {
        self.vendor = vendor
        self.gatewayHost = gatewayHost
        self.localIPv4 = localIPv4
    }
}

/// Pure, deterministic SoftAP route resolver for DJI Osmo (`192.168.2.1`) and Insta360 Luna
/// (`192.168.42.1`) direct access points.
public enum DirectSoftAPRouteResolver: Sendable {
    /// Returns `true` when `ip` is a valid client DHCP address on `vendor`'s camera SoftAP
    /// (`.2` through `.254`; excludes `.0`, `.1` gateway, and `.255` broadcast).
    public static func isAssociatedIPv4(_ ip: String, for vendor: DirectSoftAPVendor) -> Bool {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        switch vendor {
        case .djiOsmo:
            return CameraSoftAP.isAssociatedIPv4(trimmed)
        case .insta360Luna:
            let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  parts[0] == "192", parts[1] == "168", parts[2] == "42"
            else { return false }
            let last = parts[3]
            guard !last.isEmpty,
                  last.allSatisfy(\.isASCII),
                  last.allSatisfy(\.isNumber),
                  !(last.count > 1 && last.first == "0"),
                  let hostOctet = Int(last),
                  (2...254).contains(hostOctet)
            else { return false }
            return true
        }
    }

    /// Detects whether any of `localIPv4s` is associated with a known camera SoftAP subnet.
    /// When `preferredVendor` is supplied, restricts matching strictly to that vendor (never
    /// silently connecting to another vendor's camera). Only searches all vendors when `nil`.
    public static func detectRoute(
        localIPv4s: [String],
        preferredVendor: DirectSoftAPVendor? = nil
    ) -> DirectSoftAPRoute? {
        let vendorOrder: [DirectSoftAPVendor] = preferredVendor.map { [$0] } ?? DirectSoftAPVendor.allCases
        for vendor in vendorOrder {
            if let ip = localIPv4s.first(where: { isAssociatedIPv4($0, for: vendor) }) {
                return DirectSoftAPRoute(
                    vendor: vendor,
                    gatewayHost: vendor.gatewayHost,
                    localIPv4: ip.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
        return nil
    }

    /// Resolves a manual-join candidate route. When `preferredVendor` is specified, stays strictly
    /// on that vendor (matching its subnet if present, or probing its gateway directly). When
    /// `preferredVendor` is `nil` (Auto-Detect), requires a detected SoftAP client IP.
    public static func resolveManualRoute(
        localIPv4s: [String],
        preferredVendor: DirectSoftAPVendor? = nil
    ) -> DirectSoftAPRoute? {
        if let detected = detectRoute(localIPv4s: localIPv4s, preferredVendor: preferredVendor) {
            return detected
        }
        if let preferredVendor {
            return DirectSoftAPRoute(
                vendor: preferredVendor,
                gatewayHost: preferredVendor.gatewayHost,
                localIPv4: nil
            )
        }
        return nil
    }
}

/// How the controller joined the camera's Direct SoftAP.
public enum DirectSoftAPJoinPath: Equatable, Hashable, Sendable {
    /// Joined over BLE (`07/45` + `53/10` + `07/07` + `07/0E`). `appliedTemporaryHotspot` records
    /// whether StageCam actually applied a temporary `NEHotspotConfiguration` (`joinOnce = true`)
    /// so teardown removes ONLY configurations that StageCam created.
    case bleAutoJoin(bleIdentifier: UUID, ssid: String, wpa3: Bool, appliedTemporaryHotspot: Bool = true)
    /// Joined manually by the operator in iOS Settings > Wi-Fi (`192.168.2.1` or `192.168.42.1`).
    /// Teardown MUST NOT call `removeConfiguration(forSSID:)`.
    case manualSettings(detectedSSID: String?)

    /// Non-nil ONLY when StageCam applied a temporary `NEHotspotConfiguration` via BLE Auto-Join.
    public var temporaryHotspotSSID: String? {
        switch self {
        case .bleAutoJoin(_, let ssid, _, let appliedTemporaryHotspot):
            guard appliedTemporaryHotspot else { return nil }
            let trimmed = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .manualSettings:
            return nil
        }
    }

    public var displaySSID: String? {
        switch self {
        case .bleAutoJoin(_, let ssid, _, _):
            return ssid.isEmpty ? nil : ssid
        case .manualSettings(let detectedSSID):
            guard let detectedSSID, !detectedSSID.isEmpty else { return nil }
            return detectedSSID
        }
    }

    public var displayLabel: String {
        switch self {
        case .bleAutoJoin(_, _, _, let applied):
            applied ? "BLE Auto-Join (Temporary)" : "BLE Direct (Existing Wi-Fi)"
        case .manualSettings:
            "Manual Wi-Fi Settings"
        }
    }
}

/// Camera SoftAP credentials read over BLE (`07/07` SSID + `07/0E` passphrase).
/// Redacts `passphrase` in all string descriptions so secrets never appear in logs.
public struct DirectSoftAPCredentials: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let ssid: String
    public let passphrase: String
    public let wpa3: Bool
    public let stationIdentity: Data?

    public init(ssid: String, passphrase: String, wpa3: Bool, stationIdentity: Data? = nil) {
        self.ssid = ssid
        self.passphrase = passphrase
        self.wpa3 = wpa3
        self.stationIdentity = stationIdentity
    }

    public var description: String {
        "DirectSoftAPCredentials(ssid: \(ssid), passphrase: <redacted>, wpa3: \(wpa3))"
    }

    public var debugDescription: String {
        description
    }
}

/// Outcome of a temporary hotspot join attempt, explicitly reporting whether StageCam applied
/// a new temporary `NEHotspotConfiguration` (versus reusing an already-active user Wi-Fi join).
public struct DirectSoftAPHotspotJoinOutcome: Equatable, Sendable {
    public let localIPv4: String?
    public let appliedTemporaryConfiguration: Bool

    public init(localIPv4: String?, appliedTemporaryConfiguration: Bool) {
        self.localIPv4 = localIPv4
        self.appliedTemporaryConfiguration = appliedTemporaryConfiguration
    }
}

/// Active Direct Camera Wi-Fi (SoftAP) session metadata.
/// Ephemeral — never persisted into `ShowKit` and never mutates saved `SHOW` credentials.
public struct DirectSoftAPSession: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let cameraName: String
    public let modelName: String
    public let modelId: Int?
    public let vendor: DirectSoftAPVendor
    public let gatewayHost: String
    public let localIPv4: String?
    public let joinPath: DirectSoftAPJoinPath
    /// Optional non-mutating link to a matching saved `KitCamera` UUID for display context only.
    public let matchedKitCameraID: UUID?
    public let connectedAt: Date

    public init(
        id: UUID,
        cameraName: String,
        modelName: String,
        modelId: Int?,
        vendor: DirectSoftAPVendor,
        gatewayHost: String,
        localIPv4: String?,
        joinPath: DirectSoftAPJoinPath,
        matchedKitCameraID: UUID? = nil,
        connectedAt: Date
    ) {
        self.id = id
        self.cameraName = cameraName
        self.modelName = modelName
        self.modelId = modelId
        self.vendor = vendor
        self.gatewayHost = gatewayHost
        self.localIPv4 = localIPv4
        self.joinPath = joinPath
        self.matchedKitCameraID = matchedKitCameraID
        self.connectedAt = connectedAt
    }
}

/// Explicit lifecycle state machine for Direct Camera Wi-Fi (SoftAP) mode.
public enum DirectSoftAPState: Equatable, Sendable {
    case idle
    case joiningBLE(cameraName: String)
    case detectingManualSoftAP
    case connected(DirectSoftAPSession)
    case disconnecting
    case failed(String)

    public var isActive: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isBusy: Bool {
        switch self {
        case .joiningBLE, .detectingManualSoftAP, .disconnecting: true
        case .idle, .connected, .failed: false
        }
    }

    public var connectedSession: DirectSoftAPSession? {
        if case .connected(let session) = self { return session }
        return nil
    }

    public var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

// MARK: - Hard Active-Recording Guardrail

/// Minimal camera recording and command snapshot evaluated before allowing Direct SoftAP entry
/// or wireless media offload.
public struct DirectSoftAPCameraSnapshot: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let isConnected: Bool
    public let recording: RecordingState
    public let isCommandInFlight: Bool

    public init(
        cameraID: UUID,
        nickname: String,
        isConnected: Bool,
        recording: RecordingState,
        isCommandInFlight: Bool = false
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.isConnected = isConnected
        self.recording = recording
        self.isCommandInFlight = isCommandInFlight
    }
}

/// Hard safety refusal reason preventing Direct SoftAP entry whenever joining a camera AP would
/// disconnect the controller from a `SHOW` LAN with active, uncertain, or transitioning recording,
/// or collide with station commissioning.
public enum DirectSoftAPBlockReason: Equatable, Hashable, LocalizedError, Sendable {
    case recordingInProgress(cameraNames: [String])
    case recordingStateUnknown(cameraNames: [String])
    case commandInFlight(cameraNames: [String])
    case groupCommandInFlight
    case commissioningInProgress

    public var errorDescription: String? {
        switch self {
        case .recordingInProgress(let names):
            let list = names.joined(separator: ", ")
            return "Direct Camera Wi-Fi is locked while recording (\(list)). Joining a camera SoftAP disconnects this controller from the show Wi-Fi network. Stop all cameras first."
        case .recordingStateUnknown(let names):
            let list = names.joined(separator: ", ")
            return "Direct Camera Wi-Fi is locked because recording state is unknown (\(list)). Wait for confirmed STOPPED telemetry before leaving the show Wi-Fi network."
        case .commandInFlight(let names):
            let list = names.joined(separator: ", ")
            return "Direct Camera Wi-Fi is locked while a recording or control command is in flight (\(list)). Wait for confirmation first."
        case .groupCommandInFlight:
            return "Direct Camera Wi-Fi is locked while a group recording command is in flight."
        case .commissioningInProgress:
            return "Direct Camera Wi-Fi is locked while a camera is joining your SHOW Wi-Fi network."
        }
    }
}

/// Pure safety policy enforcing StageCam's active-recording lock before entering Direct SoftAP mode.
public enum DirectSoftAPPolicy: Sendable {
    /// Refuses entry if ANY camera (saved DJI, iPhone Camera Node, or active Direct session) is
    /// confirmed recording, connected with `.unknown` recording state, or has a recording/group
    /// command or station commissioning in flight. Offline/disconnected cameras do not block entry.
    public static func entryBlockReason(
        cameras: [DirectSoftAPCameraSnapshot],
        isGroupCommandInFlight: Bool = false,
        isCommissioningInProgress: Bool = false
    ) -> DirectSoftAPBlockReason? {
        var recordingNames: [String] = []
        var unknownNames: [String] = []
        var busyNames: [String] = []
        for camera in cameras {
            if camera.recording.isConfirmedRecording {
                recordingNames.append(camera.nickname)
            } else if camera.isConnected && camera.recording == .unknown {
                unknownNames.append(camera.nickname)
            } else if camera.isCommandInFlight {
                busyNames.append(camera.nickname)
            }
        }
        if !recordingNames.isEmpty {
            return .recordingInProgress(cameraNames: recordingNames)
        }
        if !unknownNames.isEmpty {
            return .recordingStateUnknown(cameraNames: unknownNames)
        }
        if !busyNames.isEmpty {
            return .commandInFlight(cameraNames: busyNames)
        }
        if isGroupCommandInFlight {
            return .groupCommandInFlight
        }
        if isCommissioningInProgress {
            return .commissioningInProgress
        }
        return nil
    }
}

/// Errors raised during Direct Camera Wi-Fi (SoftAP) setup or teardown.
public enum DirectSoftAPError: Error, Equatable, LocalizedError, Sendable {
    case blocked(DirectSoftAPBlockReason)
    case busy
    case bluetoothUnavailable(String)
    case credentialsUnavailable(String)
    case hotspotJoinFailed(String)
    case manualSoftAPNotDetected
    case gatewayUnreachable(host: String, vendor: DirectSoftAPVendor)
    case datalinkFailed(String)
    case stationCommissioningForbiddenInDirectMode

    public var errorDescription: String? {
        switch self {
        case .blocked(let reason):
            return reason.localizedDescription
        case .busy:
            return "A Direct Camera Wi-Fi connection or disconnect is already in progress."
        case .bluetoothUnavailable(let detail):
            return detail
        case .credentialsUnavailable(let detail):
            return detail
        case .hotspotJoinFailed(let detail):
            return detail
        case .manualSoftAPNotDetected:
            return "No camera SoftAP detected. Join the camera's Wi-Fi in Settings > Wi-Fi (192.168.2.1 for DJI Osmo or 192.168.42.1 for Insta360 Luna), then tap Detect Again."
        case .gatewayUnreachable(let host, let vendor):
            return "\(vendor.displayName) SoftAP did not answer at \(host). Confirm this device is connected to the camera's Wi-Fi network and the camera is awake."
        case .datalinkFailed(let detail):
            return "Could not open direct camera session: \(detail)"
        case .stationCommissioningForbiddenInDirectMode:
            return "Station Wi-Fi commissioning is forbidden in Direct Camera Wi-Fi mode."
        }
    }
}

// MARK: - Transport Seam

/// Platform-neutral transport seam separating Direct SoftAP policy, state machine, and teardown
/// from CoreBluetooth / `NEHotspotConfigurationManager` / `DjiAppleDatalink` so every path is
/// unit-tested deterministically without physical hardware.
@MainActor
public protocol DirectSoftAPTransport: AnyObject {
    /// Pairs over BLE (`07/45`), wakes AP (`53/10`), and reads SoftAP SSID (`07/07`) and passphrase
    /// (`07/0E`). MUST NEVER push `SHOW` station credentials onto the camera, and MUST check
    /// `isEntryAllowed()` before transmitting any AP-reset (`07/48 00`) frame.
    func readSoftAPCredentialsOverBLE(
        camera: DJIDiscoveredCamera,
        isEntryAllowed: @escaping @MainActor () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials

    /// Joins the camera SoftAP temporarily (`joinOnce = true`) and waits until the camera AP path
    /// is ready, returning the local SoftAP IPv4 and whether a temporary hotspot config was applied.
    func joinTemporaryHotspot(
        ssid: String,
        passphrase: String,
        wpa3: Bool,
        isAllowedToContinue: @escaping @MainActor @Sendable () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPHotspotJoinOutcome

    /// Removes a temporary `NEHotspotConfiguration` (`removeConfiguration(forSSID:)`) applied by
    /// BLE Auto-Join so iOS rejoins the `SHOW` / home Wi-Fi cleanly.
    func removeTemporaryHotspot(ssid: String) async

    /// Returns all current local IPv4 addresses across active network interfaces.
    func currentLocalIPv4Addresses() -> [String]

    /// Returns the currently joined Wi-Fi SSID if readable by iOS (`wifi-info` entitlement).
    func currentWiFiSSID() async -> String?

    /// Probes whether the direct SoftAP gateway (`192.168.2.1` DJI or `192.168.42.1` Luna) answers.
    func probeDirectGateway(_ host: String, vendor: DirectSoftAPVendor) async -> Bool

    /// Opens a direct DJI datalink to `host` (`192.168.2.1`) without station commissioning.
    /// When `expectedIdentity` is non-empty, verifies `07/07` identity before completing registration
    /// so a swapped Osmo body at `192.168.2.1` is rejected with `DJIStationError.identityMismatch`.
    func openDirectDJIDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle
}

/// Fallback transport for non-iOS hosts (`swift test` on macOS when no mock is injected).
@MainActor
public final class UnavailableDirectSoftAPTransport: DirectSoftAPTransport {
    public init() {}

    public func readSoftAPCredentialsOverBLE(
        camera: DJIDiscoveredCamera,
        isEntryAllowed: @escaping @MainActor () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials {
        throw DirectSoftAPError.bluetoothUnavailable("Direct Camera Wi-Fi BLE Auto-Join requires iOS.")
    }

    public func joinTemporaryHotspot(
        ssid: String,
        passphrase: String,
        wpa3: Bool,
        isAllowedToContinue: @escaping @MainActor @Sendable () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPHotspotJoinOutcome {
        throw DirectSoftAPError.hotspotJoinFailed("Temporary HotspotConfiguration requires iOS.")
    }

    public func removeTemporaryHotspot(ssid: String) async {}
    public func currentLocalIPv4Addresses() -> [String] { [] }
    public func currentWiFiSSID() async -> String? { nil }
    public func probeDirectGateway(_ host: String, vendor: DirectSoftAPVendor) async -> Bool { false }

    public func openDirectDJIDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        throw DirectSoftAPError.datalinkFailed("Direct Camera Wi-Fi datalink requires iOS.")
    }
}

// MARK: - Ephemeral Direct-Only DJIStationTransport Bridge

/// Bridges `DirectSoftAPTransport` into `DJIStationSession` strictly for Direct SoftAP mode.
/// Hard invariant: `commissionToStation` ALWAYS throws `stationCommissioningForbiddenInDirectMode`
/// so `SHOW` credentials can never be transmitted to a camera in Direct mode.
@MainActor
private final class DirectSoftAPSessionTransport: DJIStationTransport {
    private let directTransport: any DirectSoftAPTransport
    private let gatewayHost: String

    init(directTransport: any DirectSoftAPTransport, gatewayHost: String) {
        self.directTransport = directTransport
        self.gatewayHost = gatewayHost
    }

    func localStationAddress() -> String? {
        DirectSoftAPRouteResolver.detectRoute(
            localIPv4s: directTransport.currentLocalIPv4Addresses(),
            preferredVendor: .djiOsmo
        )?.localIPv4 ?? directTransport.currentLocalIPv4Addresses().first
    }

    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] {
        []
    }

    func probeHost(_ host: String) async -> Bool {
        await directTransport.probeDirectGateway(host, vendor: .djiOsmo)
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        try await directTransport.openDirectDJIDatalink(
            host: host.isEmpty ? gatewayHost : host,
            model: model,
            expectedIdentity: expectedIdentity,
            onFrame: onFrame
        )
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBLEScan() {}

    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        throw DirectSoftAPError.stationCommissioningForbiddenInDirectMode
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        false
    }
}

// MARK: - Direct SoftAP Coordinator

/// Coordinates router-free Direct Camera Wi-Fi (SoftAP) sessions for DJI Osmo (`192.168.2.1`) and
/// Insta360 Luna (`192.168.42.1`) without mutating saved `SHOW` kit credentials.
///
/// Hard safety guarantees:
/// 1. Refuses entry whenever ANY camera (saved DJI, iPhone Camera Node, or active Direct session)
///    is actively recording, connected with `.unknown` recording state, has a recording/group
///    command in flight, or while station commissioning is active.
/// 2. Cancels in-flight entry immediately if recording begins mid-join.
/// 3. Never pushes `SHOW` station credentials onto the camera and never modifies `ShowKit` or Keychain.
/// 4. Cleanly drains playback mode before closing the datalink, removes ONLY a temporary
///    `NEHotspotConfiguration` applied by StageCam (never removing user-created Settings Wi-Fi),
///    and restores station-mode UI state without ever sending stop-recording.
@MainActor
@Observable
public final class DirectSoftAPCoordinator {
    public private(set) var state: DirectSoftAPState = .idle
    public private(set) var statusDetail: String?
    /// Non-nil when an entry/switch attempt was refused while an existing Direct session remained
    /// `.connected` (preserves `.connected` state and disconnect controls without clobbering them).
    public private(set) var lastRefusalMessage: String?
    /// Ephemeral `DJIStationSession` for an active DJI Direct SoftAP connection (`192.168.2.1`),
    /// feeding directly into `MediaOffloadCoordinator`, `CameraInspectorView`, and live preview.
    public private(set) var activeDJISession: DJIStationSession?
    /// Tracks ONLY an SSID for which StageCam applied a temporary `NEHotspotConfiguration` so
    /// teardown always removes it and manual/already-joined Wi-Fi profiles are never removed.
    public private(set) var temporaryJoinedSSID: String?

    @ObservationIgnored private let transport: any DirectSoftAPTransport
    @ObservationIgnored private let cameraSnapshotsProvider: @MainActor () -> [DirectSoftAPCameraSnapshot]
    @ObservationIgnored private let isGroupCommandInFlightProvider: @MainActor () -> Bool
    @ObservationIgnored private let isCommissioningProvider: @MainActor () -> Bool
    @ObservationIgnored private let kitCamerasProvider: @MainActor () -> [KitCamera]
    @ObservationIgnored private let bluetoothGate: BluetoothSerialGate
    @ObservationIgnored private let onBeforeEnteringDirectMode: @MainActor () -> Void
    @ObservationIgnored private let onSessionCreated: (@MainActor (DJIStationSession) -> Void)?
    @ObservationIgnored private let onBeforeDisconnect: (@MainActor (UUID) async -> Void)?
    @ObservationIgnored private let onDisconnected: @MainActor (UUID?) -> Void
    @ObservationIgnored private let timing: DJIStationSession.TimingPolicy
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let logStore: SessionLogStore?

    @ObservationIgnored private var activeEntryTask: Task<DirectSoftAPSession?, Never>?
    @ObservationIgnored private var activeEntryTaskID: UUID?
    @ObservationIgnored private var entryCancelledForRecording = false
    @ObservationIgnored private var entryToken = UUID()
    @ObservationIgnored private var ownsBluetoothGate = false
    @ObservationIgnored private var isIntentionalTeardown = false

    public init(
        transport: any DirectSoftAPTransport,
        cameraSnapshotsProvider: @escaping @MainActor () -> [DirectSoftAPCameraSnapshot],
        isGroupCommandInFlightProvider: @escaping @MainActor () -> Bool = { false },
        isCommissioningProvider: @escaping @MainActor () -> Bool = { false },
        kitCamerasProvider: @escaping @MainActor () -> [KitCamera] = { [] },
        bluetoothGate: BluetoothSerialGate = BluetoothSerialGate(),
        onBeforeEnteringDirectMode: @escaping @MainActor () -> Void = {},
        onSessionCreated: (@MainActor (DJIStationSession) -> Void)? = nil,
        onBeforeDisconnect: (@MainActor (UUID) async -> Void)? = nil,
        onDisconnected: @escaping @MainActor (UUID?) -> Void = { _ in },
        timing: DJIStationSession.TimingPolicy = .init(),
        dateNow: @escaping @Sendable () -> Date = Date.init,
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.transport = transport
        self.cameraSnapshotsProvider = cameraSnapshotsProvider
        self.isGroupCommandInFlightProvider = isGroupCommandInFlightProvider
        self.isCommissioningProvider = isCommissioningProvider
        self.kitCamerasProvider = kitCamerasProvider
        self.bluetoothGate = bluetoothGate
        self.onBeforeEnteringDirectMode = onBeforeEnteringDirectMode
        self.onSessionCreated = onSessionCreated
        self.onBeforeDisconnect = onBeforeDisconnect
        self.onDisconnected = onDisconnected
        self.timing = timing
        self.dateNow = dateNow
        self.logStore = logStore
    }

    /// Evaluates the hard active-recording and commissioning guardrail across ALL cameras
    /// (saved kit cameras AND any active Direct SoftAP session).
    public func entryBlockReason() -> DirectSoftAPBlockReason? {
        var snapshots = cameraSnapshotsProvider()
        if let direct = activeDJISession,
           !snapshots.contains(where: { $0.cameraID == direct.cameraID })
        {
            snapshots.append(
                DirectSoftAPCameraSnapshot(
                    cameraID: direct.cameraID,
                    nickname: direct.camera.nickname,
                    isConnected: direct.linkStatus.isConnected,
                    recording: direct.telemetry.recording,
                    isCommandInFlight: direct.isCommandInFlight
                )
            )
        }
        let externalBluetoothCommissioning = bluetoothGate.isBusy && !ownsBluetoothGate
        return DirectSoftAPPolicy.entryBlockReason(
            cameras: snapshots,
            isGroupCommandInFlight: isGroupCommandInFlightProvider(),
            isCommissioningInProgress: isCommissioningProvider() || externalBluetoothCommissioning
        )
    }

    public var isBlockedByRecording: Bool {
        entryBlockReason() != nil
    }

    public var activeSession: DirectSoftAPSession? {
        state.connectedSession
    }

    public var isDirectModeActive: Bool {
        state.isActive
    }

    public func clearError() {
        lastRefusalMessage = nil
        if case .failed = state {
            state = .idle
            statusDetail = nil
        }
    }

    /// Immediately cancels any in-flight Direct SoftAP join/detection when recording begins so a
    /// background Wi-Fi join can never disconnect the controller from `SHOW` while rolling.
    public func cancelPendingEntryForRecording() {
        guard let task = activeEntryTask else { return }
        entryCancelledForRecording = true
        entryToken = UUID()
        task.cancel()
        log("cancelled pending Direct SoftAP entry because recording started")
    }

    /// Cancels and awaits any in-flight Direct SoftAP entry before transmitting a Start Recording
    /// command so BLE / Wi-Fi mutations never race with `Start All` or single-camera Start.
    public func cancelAndDrainPendingEntryForRecording() async {
        guard let task = activeEntryTask else { return }
        cancelPendingEntryForRecording()
        _ = await task.value
    }

    /// One-tap BLE Auto-Join: pairs via BLE (`07/45`), wakes AP (`53/10`), reads camera SoftAP
    /// SSID (`07/07`) and passphrase (`07/0E`), joins temporarily (`joinOnce = true`), and opens a
    /// direct DJI session at `192.168.2.1` without touching `SHOW` credentials.
    @discardableResult
    public func joinViaBLE(camera: DJIDiscoveredCamera) async -> DirectSoftAPSession? {
        guard !state.isBusy, activeEntryTask == nil else {
            return nil
        }
        if let block = entryBlockReason() {
            recordEntryRefusal(block.localizedDescription, context: "BLE auto-join")
            return nil
        }
        if activeSession != nil || activeDJISession != nil || temporaryJoinedSSID != nil {
            await disconnectDirectSoftAP()
        }
        if let block = entryBlockReason() {
            recordEntryRefusal(block.localizedDescription, context: "BLE auto-join after teardown")
            return nil
        }

        lastRefusalMessage = nil
        let myToken = UUID()
        let myTaskID = UUID()
        entryToken = myToken
        entryCancelledForRecording = false
        let task = Task<DirectSoftAPSession?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                if self.activeEntryTaskID == myTaskID {
                    self.activeEntryTask = nil
                    self.activeEntryTaskID = nil
                }
            }
            return await self.performBLEAutoJoin(camera: camera, token: myToken)
        }
        activeEntryTaskID = myTaskID
        activeEntryTask = task
        return await task.value
    }

    /// Manual-join fallback: detects an already-joined camera SoftAP (`192.168.2.1` DJI Osmo or
    /// `192.168.42.1` Insta360 Luna) from iOS Settings Wi-Fi without BLE or station commissioning.
    @discardableResult
    public func connectManualSoftAP(
        preferredVendor: DirectSoftAPVendor? = nil,
        cameraName: String? = nil,
        modelName: String? = nil,
        modelId: Int? = nil
    ) async -> DirectSoftAPSession? {
        guard !state.isBusy, activeEntryTask == nil else {
            return nil
        }
        if let block = entryBlockReason() {
            recordEntryRefusal(block.localizedDescription, context: "manual SoftAP")
            return nil
        }
        if activeSession != nil || activeDJISession != nil || temporaryJoinedSSID != nil {
            await disconnectDirectSoftAP()
        }
        if let block = entryBlockReason() {
            recordEntryRefusal(block.localizedDescription, context: "manual SoftAP after teardown")
            return nil
        }

        lastRefusalMessage = nil
        let myToken = UUID()
        let myTaskID = UUID()
        entryToken = myToken
        entryCancelledForRecording = false
        let task = Task<DirectSoftAPSession?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                if self.activeEntryTaskID == myTaskID {
                    self.activeEntryTask = nil
                    self.activeEntryTaskID = nil
                }
            }
            return await self.performManualSoftAPConnect(
                preferredVendor: preferredVendor,
                cameraName: cameraName,
                modelName: modelName,
                modelId: modelId,
                token: myToken
            )
        }
        activeEntryTaskID = myTaskID
        activeEntryTask = task
        return await task.value
    }

    private func recordEntryRefusal(_ message: String, context: String) {
        if state.isActive {
            // Preserve active `.connected` state so disconnect controls and SHOW isolation remain intact.
            lastRefusalMessage = message
        } else {
            state = .failed(message)
            statusDetail = nil
        }
        log("\(context) blocked: \(message)")
    }

    /// Cleanly drains playback mode, closes any active Direct SoftAP session, removes ONLY a
    /// temporary `NEHotspotConfiguration` applied by StageCam, and restores station-mode UI state
    /// without touching saved `SHOW` kit credentials or ever sending stop-recording.
    public func disconnectDirectSoftAP() async {
        if let pendingTask = activeEntryTask {
            entryToken = UUID()
            pendingTask.cancel()
            _ = await pendingTask.value
            activeEntryTask = nil
            activeEntryTaskID = nil
        }
        lastRefusalMessage = nil

        let hadSession = activeDJISession != nil || activeSession != nil
        let ssidToRemove = temporaryJoinedSSID
        let disconnectedCameraID = activeDJISession?.cameraID ?? activeSession?.id

        guard hadSession || ssidToRemove != nil || state != .idle else {
            return
        }

        isIntentionalTeardown = true
        defer { isIntentionalTeardown = false }

        state = .disconnecting
        statusDetail = ssidToRemove != nil
            ? "Removing temporary camera Wi-Fi configuration…"
            : "Closing direct camera session…"

        // Drain any in-progress media browse (0x02/0x0C exit-playback) BEFORE closing the datalink.
        if let disconnectedCameraID {
            await onBeforeDisconnect?(disconnectedCameraID)
        }

        if let session = activeDJISession {
            session.onReconnectExhausted = nil
            session.onLinkDropped = nil
            // Hard safety rule: disconnect() closes local sockets only and NEVER sends stop-record.
            session.disconnect()
            activeDJISession = nil
        }

        temporaryJoinedSSID = nil
        if let ssid = ssidToRemove {
            log("removing temporary hotspot configuration ssid=\(ssid)")
            await transport.removeTemporaryHotspot(ssid: ssid)
        }

        state = .idle
        statusDetail = nil
        onDisconnected(disconnectedCameraID)
        log("direct SoftAP disconnected cleanly (SHOW credentials untouched)")
    }

    // MARK: - Private Entry Workflows

    private func performBLEAutoJoin(
        camera: DJIDiscoveredCamera,
        token myToken: UUID
    ) async -> DirectSoftAPSession? {
        onBeforeEnteringDirectMode()
        state = .joiningBLE(cameraName: camera.name)
        statusDetail = "Connecting to \(camera.name) over Bluetooth…"
        log("BLE auto-join start camera=\(camera.name) model=\(camera.modelName)")

        var appliedHotspotSSID: String?
        var provisionalSession: DJIStationSession?
        do {
            let credentials: DirectSoftAPCredentials = try await bluetoothGate.withExclusiveAccess(
                onWaiting: { [weak self] in
                    self?.statusDetail = "Waiting for Bluetooth…"
                },
                operation: { [weak self] in
                    guard let self, self.entryToken == myToken else { throw CancellationError() }
                    self.ownsBluetoothGate = true
                    defer { self.ownsBluetoothGate = false }
                    if let block = self.entryBlockReason() {
                        throw DirectSoftAPError.blocked(block)
                    }
                    return try await self.transport.readSoftAPCredentialsOverBLE(
                        camera: camera,
                        isEntryAllowed: { [weak self] in
                            guard let self else { return false }
                            return self.entryToken == myToken
                                && !self.entryCancelledForRecording
                                && self.entryBlockReason() == nil
                        },
                        progress: { [weak self] step in
                            guard let self, self.entryToken == myToken else { return }
                            self.statusDetail = step
                        }
                    )
                }
            )
            try checkEntryStillAllowed(token: myToken)

            let trimmedSSID = credentials.ssid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSSID.isEmpty else {
                throw DirectSoftAPError.credentialsUnavailable(
                    "Camera returned an empty SoftAP Wi-Fi name over Bluetooth."
                )
            }

            statusDetail = "Joining \(trimmedSSID) temporarily…"
            log("joining temporary SoftAP ssid=\(trimmedSSID) passphraseLen=\(credentials.passphrase.count)")

            let joinOutcome = try await transport.joinTemporaryHotspot(
                ssid: trimmedSSID,
                passphrase: credentials.passphrase,
                wpa3: credentials.wpa3,
                isAllowedToContinue: { [weak self] in
                    guard let self else { return false }
                    return self.entryToken == myToken
                        && !self.entryCancelledForRecording
                        && self.entryBlockReason() == nil
                },
                progress: { [weak self] step in
                    guard let self, self.entryToken == myToken else { return }
                    self.statusDetail = step
                }
            )
            if joinOutcome.appliedTemporaryConfiguration {
                appliedHotspotSSID = trimmedSSID
                temporaryJoinedSSID = trimmedSSID
            } else {
                appliedHotspotSSID = nil
                temporaryJoinedSSID = nil
            }
            try checkEntryStillAllowed(token: myToken)

            let resolvedLocalIP = joinOutcome.localIPv4
                ?? DirectSoftAPRouteResolver.detectRoute(
                    localIPv4s: transport.currentLocalIPv4Addresses(),
                    preferredVendor: .djiOsmo
                )?.localIPv4

            statusDetail = "Opening direct session to \(DirectSoftAPVendor.djiOsmo.gatewayHost)…"
            let matchedKit = matchingKitCamera(bleID: camera.id, name: camera.name)
            let displayName = matchedKit?.nickname ?? camera.name
            let djiSession = try await openDirectDJISession(
                cameraName: displayName,
                modelName: camera.modelName,
                modelId: camera.modelId,
                stationIdentity: credentials.stationIdentity,
                gatewayHost: DirectSoftAPVendor.djiOsmo.gatewayHost
            )
            provisionalSession = djiSession

            // Final recording/commissioning check AFTER datalink open and BEFORE publishing `.connected`.
            try checkEntryStillAllowed(token: myToken)

            let directSession = DirectSoftAPSession(
                id: djiSession.cameraID,
                cameraName: displayName,
                modelName: camera.modelName,
                modelId: camera.modelId,
                vendor: .djiOsmo,
                gatewayHost: DirectSoftAPVendor.djiOsmo.gatewayHost,
                localIPv4: resolvedLocalIP,
                joinPath: .bleAutoJoin(
                    bleIdentifier: camera.id,
                    ssid: trimmedSSID,
                    wpa3: credentials.wpa3,
                    appliedTemporaryHotspot: joinOutcome.appliedTemporaryConfiguration
                ),
                matchedKitCameraID: matchedKit?.id,
                connectedAt: dateNow()
            )
            attachLifecycleHandlers(to: djiSession, hasVerifiedIdentity: credentials.stationIdentity?.isEmpty == false)
            activeDJISession = djiSession
            provisionalSession = nil
            state = .connected(directSession)
            statusDetail = nil
            log("BLE auto-join connected host=\(directSession.gatewayHost) ssid=\(trimmedSSID) appliedTemp=\(joinOutcome.appliedTemporaryConfiguration)")
            return directSession
        } catch is CancellationError {
            let cancelledByRecording = entryCancelledForRecording
            await cleanupFailedEntry(
                provisionalSession: provisionalSession,
                appliedHotspotSSID: appliedHotspotSSID
            )
            if cancelledByRecording {
                state = .failed("Direct Camera Wi-Fi entry cancelled because recording started.")
            } else {
                state = .idle
            }
            statusDetail = nil
            return nil
        } catch {
            await cleanupFailedEntry(
                provisionalSession: provisionalSession,
                appliedHotspotSSID: appliedHotspotSSID
            )
            let message = error.localizedDescription
            state = .failed(message)
            statusDetail = nil
            log("BLE auto-join failed: \(message)")
            return nil
        }
    }

    private func performManualSoftAPConnect(
        preferredVendor: DirectSoftAPVendor?,
        cameraName: String?,
        modelName: String?,
        modelId: Int?,
        token myToken: UUID
    ) async -> DirectSoftAPSession? {
        onBeforeEnteringDirectMode()
        state = .detectingManualSoftAP
        statusDetail = "Checking for direct camera Wi-Fi (192.168.2.1 / 192.168.42.1)…"
        log("manual SoftAP detection start preferredVendor=\(preferredVendor?.rawValue ?? "auto")")

        var provisionalSession: DJIStationSession?
        do {
            let localIPs = transport.currentLocalIPv4Addresses()
            let detectedSSID = await transport.currentWiFiSSID()
            try checkEntryStillAllowed(token: myToken)

            guard let route = DirectSoftAPRouteResolver.resolveManualRoute(
                localIPv4s: localIPs,
                preferredVendor: preferredVendor
            ) else {
                throw DirectSoftAPError.manualSoftAPNotDetected
            }

            statusDetail = "Probing \(route.vendor.displayName) at \(route.gatewayHost)…"
            let reachable = await transport.probeDirectGateway(route.gatewayHost, vendor: route.vendor)
            try checkEntryStillAllowed(token: myToken)
            guard reachable else {
                throw DirectSoftAPError.gatewayUnreachable(host: route.gatewayHost, vendor: route.vendor)
            }

            let trimmedCustomName = cameraName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName: String
            if let trimmedCustomName, !trimmedCustomName.isEmpty {
                resolvedName = trimmedCustomName
            } else if let detectedSSID, !detectedSSID.isEmpty {
                resolvedName = detectedSSID
            } else {
                resolvedName = "\(route.vendor.displayName) Direct"
            }

            let resolvedModelName: String
            if let modelName, !modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedModelName = modelName
            } else if let detectedSSID, !detectedSSID.isEmpty, route.vendor == .djiOsmo {
                resolvedModelName = CameraModel.resolve(modelId: modelId, name: detectedSSID).name
            } else {
                resolvedModelName = route.vendor.displayName
            }

            // Manual-join NEVER sets temporaryJoinedSSID so teardown never removes user-managed Wi-Fi.
            temporaryJoinedSSID = nil

            switch route.vendor {
            case .djiOsmo:
                statusDetail = "Opening direct DJI session at \(route.gatewayHost)…"
                let djiSession = try await openDirectDJISession(
                    cameraName: resolvedName,
                    modelName: resolvedModelName,
                    modelId: modelId,
                    stationIdentity: nil,
                    gatewayHost: route.gatewayHost
                )
                provisionalSession = djiSession

                // Final recording/commissioning check AFTER datalink open and BEFORE publishing `.connected`.
                try checkEntryStillAllowed(token: myToken)

                let directSession = DirectSoftAPSession(
                    id: djiSession.cameraID,
                    cameraName: resolvedName,
                    modelName: resolvedModelName,
                    modelId: modelId,
                    vendor: .djiOsmo,
                    gatewayHost: route.gatewayHost,
                    localIPv4: route.localIPv4,
                    joinPath: .manualSettings(detectedSSID: detectedSSID),
                    matchedKitCameraID: matchingKitCamera(bleID: nil, name: resolvedName)?.id,
                    connectedAt: dateNow()
                )
                attachLifecycleHandlers(to: djiSession, hasVerifiedIdentity: false)
                activeDJISession = djiSession
                provisionalSession = nil
                state = .connected(directSession)
                statusDetail = nil
                log("manual SoftAP connected vendor=djiOsmo host=\(route.gatewayHost)")
                return directSession

            case .insta360Luna:
                try checkEntryStillAllowed(token: myToken)
                let directSession = DirectSoftAPSession(
                    id: UUID(),
                    cameraName: resolvedName,
                    modelName: resolvedModelName,
                    modelId: modelId,
                    vendor: .insta360Luna,
                    gatewayHost: route.gatewayHost,
                    localIPv4: route.localIPv4,
                    joinPath: .manualSettings(detectedSSID: detectedSSID),
                    matchedKitCameraID: nil,
                    connectedAt: dateNow()
                )
                activeDJISession = nil
                state = .connected(directSession)
                statusDetail = nil
                log("manual SoftAP connected vendor=insta360Luna host=\(route.gatewayHost)")
                return directSession
            }
        } catch is CancellationError {
            let cancelledByRecording = entryCancelledForRecording
            await cleanupFailedEntry(provisionalSession: provisionalSession, appliedHotspotSSID: nil)
            if cancelledByRecording {
                state = .failed("Direct Camera Wi-Fi entry cancelled because recording started.")
            } else {
                state = .idle
            }
            statusDetail = nil
            return nil
        } catch {
            await cleanupFailedEntry(provisionalSession: provisionalSession, appliedHotspotSSID: nil)
            let message = error.localizedDescription
            state = .failed(message)
            statusDetail = nil
            log("manual SoftAP failed: \(message)")
            return nil
        }
    }

    // MARK: - Private Helpers

    private func checkEntryStillAllowed(token: UUID) throws {
        try Task.checkCancellation()
        guard entryToken == token, !entryCancelledForRecording else {
            throw CancellationError()
        }
        if let block = entryBlockReason() {
            throw DirectSoftAPError.blocked(block)
        }
    }

    private func openDirectDJISession(
        cameraName: String,
        modelName: String,
        modelId: Int?,
        stationIdentity: Data?,
        gatewayHost: String
    ) async throws -> DJIStationSession {
        let ephemeralCamera = KitCamera(
            id: UUID(),
            nickname: cameraName,
            family: .djiStation,
            modelName: modelName,
            modelId: modelId,
            bleIdentifier: nil,
            bleAdvertisedName: nil,
            stationIdentity: stationIdentity,
            lastKnownHost: gatewayHost
        )
        let sessionTransport = DirectSoftAPSessionTransport(
            directTransport: transport,
            gatewayHost: gatewayHost
        )
        // Manual joins have no verified BLE `07/07` identity; disable automatic reconnect so a link
        // drop can never silently reconnect onto a different Osmo body sharing `192.168.2.1`.
        var effectiveTiming = timing
        if stationIdentity == nil || stationIdentity?.isEmpty == true {
            effectiveTiming.reconnectDelays = []
        }
        // Hard invariant: showNetworkCredentials returns nil and onCameraUpdated is a no-op so
        // Direct SoftAP mode NEVER reads SHOW passwords or mutates ShowKit.
        let session = DJIStationSession(
            camera: ephemeralCamera,
            transport: sessionTransport,
            bluetoothGate: bluetoothGate,
            claimedHosts: { [] },
            showNetworkCredentials: { nil },
            onCameraUpdated: { _ in },
            timing: effectiveTiming,
            dateNow: dateNow,
            logStore: logStore
        )
        onSessionCreated?(session)
        await session.connect(explicitHost: gatewayHost, allowBLEFallback: false)
        guard session.linkStatus.isConnected else {
            let reason = session.lastError ?? "Could not reach camera at \(gatewayHost)."
            session.disconnect()
            throw DirectSoftAPError.datalinkFailed(reason)
        }
        return session
    }

    private func attachLifecycleHandlers(
        to session: DJIStationSession,
        hasVerifiedIdentity: Bool
    ) {
        let sessionCameraID = session.cameraID
        session.onReconnectExhausted = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handlePermanentLinkLoss(for: sessionCameraID)
            }
        }
        if !hasVerifiedIdentity {
            // Manual sessions disable automatic reconnect (`reconnectDelays: []`), so onLinkDropped
            // leads straight into reconnect exhaustion -> permanent loss teardown.
            session.onLinkDropped = { [weak self] in
                guard let self, !self.isIntentionalTeardown else { return }
                self.log("manual direct SoftAP link dropped (no verified identity; will tear down on reconnect exhaustion)")
            }
        }
    }

    private func handlePermanentLinkLoss(for cameraID: UUID) async {
        guard !isIntentionalTeardown else { return }
        guard let current = activeDJISession, current.cameraID == cameraID else { return }

        log("direct SoftAP link permanently lost for \(current.camera.nickname); cleaning up")
        await onBeforeDisconnect?(cameraID)
        guard activeDJISession?.cameraID == cameraID else { return }

        current.onReconnectExhausted = nil
        current.onLinkDropped = nil
        current.disconnect()
        activeDJISession = nil

        let ssidToRemove = temporaryJoinedSSID
        temporaryJoinedSSID = nil
        if let ssid = ssidToRemove {
            log("removing temporary hotspot configuration after permanent link loss ssid=\(ssid)")
            await transport.removeTemporaryHotspot(ssid: ssid)
        }

        state = .failed("Direct camera Wi-Fi link lost. Reconnect or return to your SHOW network.")
        statusDetail = nil
        onDisconnected(cameraID)
    }

    private func cleanupFailedEntry(
        provisionalSession: DJIStationSession?,
        appliedHotspotSSID: String?
    ) async {
        if let provisionalSession {
            provisionalSession.onReconnectExhausted = nil
            provisionalSession.onLinkDropped = nil
            provisionalSession.disconnect()
        }
        if let session = activeDJISession {
            session.onReconnectExhausted = nil
            session.onLinkDropped = nil
            session.disconnect()
            activeDJISession = nil
        }
        let ssidToRemove = appliedHotspotSSID ?? temporaryJoinedSSID
        temporaryJoinedSSID = nil
        if let ssid = ssidToRemove {
            log("cleaning up temporary hotspot configuration after failed join ssid=\(ssid)")
            await transport.removeTemporaryHotspot(ssid: ssid)
        }
        onDisconnected(provisionalSession?.cameraID)
    }

    private func matchingKitCamera(bleID: UUID?, name: String) -> KitCamera? {
        let cameras = kitCamerasProvider()
        if let bleID, let byBLE = cameras.first(where: { $0.bleIdentifier == bleID }) {
            return byBLE
        }
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        return cameras.first {
            $0.nickname.lowercased() == normalized
                || $0.bleAdvertisedName?.lowercased() == normalized
        }
    }

    private func log(_ line: String) {
        logStore?.append("softap", line)
    }
}

// MARK: - Real iOS Direct SoftAP Transport (OpenCineDJIApple)

/// OpenCine may request removals for retries and other configured Osmo networks. Only a
/// successful temporary apply by this owner grants permission to remove an exact SSID.
@MainActor
final class DirectHotspotOwner {
    private let native: CameraHotspotOperations
    private let currentSSID: @MainActor @Sendable () async -> String?
    private let configuredSSIDs: @MainActor @Sendable () async throws -> [String]
    private var joining = false
    private var retrySSID: String?
    private var lastRemoval: (ssid: String, until: ContinuousClock.Instant)?
    private var protectedSSID: String?
    private(set) var ownedSSID: String?

    init(
        native: CameraHotspotOperations,
        currentSSID: @escaping @MainActor @Sendable () async -> String?,
        configuredSSIDs: @escaping @MainActor @Sendable () async throws -> [String]
    ) {
        self.native = native
        self.currentSSID = currentSSID
        self.configuredSSIDs = configuredSSIDs
    }

    var host: CameraHotspotHost {
        CameraHotspotHost(
            withAttempt: { [weak self] isCurrent, body in
                guard let self else { throw CancellationError() }
                try await self.withAttempt(isCurrent: isCurrent, body: body)
            },
            remove: { [weak self] ssid, isCurrent in
                guard let self, !self.joining, isCurrent() else { return }
                self.removeIfOwned(ssid)
            },
            currentSSID: currentSSID,
            // OpenCine uses this list only to drop other saved camera networks.
            configuredSSIDs: { [] }
        )
    }

    private func removeIfOwned(_ ssid: String) {
        guard let ownedSSID, ownedSSID.utf8.elementsEqual(ssid.utf8) else { return }
        self.ownedSSID = nil
        if joining { retrySSID = ownedSSID }
        lastRemoval = (ownedSSID, .now + .seconds(1))
        native.remove(ownedSSID)
    }

    // Before OpenCine's already-connected shortcut, give a recently removed profile time
    // to disappear. Never reuse permission to apply across separate attempts.
    private func waitForRemoval(isCurrent: CameraNetworkIsCurrent) async throws {
        guard let lastRemoval else { return }
        while ContinuousClock.now < lastRemoval.until {
            let current = await currentSSID()
            guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
            let configured = try await configuredSSIDs()
            guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
            if current != lastRemoval.ssid && !configured.contains(lastRemoval.ssid) { break }
            try await Task.sleep(for: .milliseconds(100))
            guard isCurrent() else { throw CancellationError() }
        }
        self.lastRemoval = nil
    }

    private func withAttempt(
        isCurrent: @escaping CameraNetworkIsCurrent,
        body: @escaping CameraHotspotAttemptBody
    ) async throws {
        guard !joining, ownedSSID == nil else { throw DirectSoftAPError.busy }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        joining = true
        defer {
            joining = false
            retrySSID = nil
            protectedSSID = nil
        }
        try await waitForRemoval(isCurrent: isCurrent)
        let operations = CameraHotspotOperations(
            apply: { configuration in
                try await self.apply(configuration, isCurrent: isCurrent)
            },
            remove: { ssid in self.removeIfOwned(ssid) }
        )
        do {
            try await body(operations)
            guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        } catch {
            if let ownedSSID { removeIfOwned(ownedSSID) }
            if Task.isCancelled || !isCurrent() { throw CancellationError() }
            if let protectedSSID, (error as? CameraHotspotJoinRefusal)?.reason == .joinOnceNotSupported {
                throw DirectSoftAPError.hotspotJoinFailed(
                    "StageCam kept the existing Wi-Fi configuration for \(protectedSSID). Join it in Settings > Wi-Fi and use Connect Manual DJI SoftAP."
                )
            }
            throw error
        }
    }

    private func apply(
        _ value: CameraHotspotConfiguration,
        isCurrent: @escaping CameraNetworkIsCurrent
    ) async throws {
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        guard value.joinOnce, case .ssid(let ssid) = value.selection, !ssid.isEmpty else {
            throw CameraHotspotJoinRefusal(reason: .invalidConfiguration, network: "")
        }
        if let ownedSSID {
            guard ownedSSID.utf8.elementsEqual(ssid.utf8) else { throw CancellationError() }
            return
        }
        // Removal has no completion callback. Both iOS lookups can still show the profile
        // we just removed. Only retries of that exact SSID in this join reuse its fresh check.
        let retry = retrySSID?.utf8.elementsEqual(ssid.utf8) == true
        if !retry {
            if protectedSSID == nil {
                let current = await currentSSID()
                guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
                if current == ssid {
                    protectedSSID = ssid
                    return
                }
                // iOS lists this app's configurations only. A failed lookup must not look empty.
                let existing = try await configuredSSIDs()
                guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
                if existing.contains(ssid) { protectedSSID = ssid }
            }
            // OpenCine stops retrying for this refusal. Translate it to manual-join guidance above.
            if protectedSSID != nil {
                throw CameraHotspotJoinRefusal(reason: .joinOnceNotSupported, network: ssid)
            }
        }
        do {
            try await native.apply(value)
            ownedSSID = ssid
        } catch {
            guard let refusal = CameraHotspotJoinRefusal(error: error as NSError, network: ssid) else {
                throw error
            }
            guard refusal.reason == .alreadyAssociated else { throw refusal }
            // The earlier removal already consumed any prior successful apply. This result
            // gives no permission to remove a second time, even on a retry.
            retrySSID = nil
            protectedSSID = ssid
        }
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
    }
}

#if os(iOS)
private extension DirectHotspotOwner {
    convenience init() {
        self.init(
            native: CameraHotspotOperations(
                apply: { value in
                    guard case .ssid(let ssid) = value.selection,
                          case .personal(let passphrase) = value.security
                    else { throw CameraHotspotJoinRefusal(reason: .invalidConfiguration, network: "") }
                    let configuration = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
                    configuration.joinOnce = true
                    // Await the native result even on cancellation. Start All drains this operation
                    // so a late Wi-Fi switch cannot race the first recording command.
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        NEHotspotConfigurationManager.shared.apply(configuration) { error in
                            if let error {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume()
                            }
                        }
                    }
                },
                remove: { NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: $0) }
            ),
            currentSSID: { await DjiAppleWiFiJoiner.currentSSID() },
            configuredSSIDs: {
                try await DjiAppleWiFiJoiner.awaitCallback(timeout: .seconds(3)) { completion in
                    NEHotspotConfigurationManager.shared.getConfiguredSSIDs { completion(.success($0)) }
                }
            }
        )
    }
}

/// Real iOS Direct Camera Wi-Fi (SoftAP) transport built directly over OpenCine's verified
/// `DjiAppleBluetoothLink`, `DjiAppleWiFiJoiner` (`joinOnce = true` via retained `CameraHotspotHost`),
/// and `DjiAppleDatalink` (`stationHost: nil` -> native `192.168.2.1` SoftAP interface pinning).
@MainActor
public final class DJIAppleDirectSoftAPTransport: DirectSoftAPTransport {
    private let hotspotOwner: DirectHotspotOwner
    private let transportHost: DjiAppleTransportHost

    public init(logSubsystem: String = "com.littledoginds.stagecam") {
        let journal: @Sendable (String) -> Void = { line in
            if line.hasPrefix("flip: ") || line.hasPrefix("feed: delivery ") {
                return
            }
            SessionLogStore.shared.append("softap", line)
        }
        let owner = DirectHotspotOwner()
        self.hotspotOwner = owner
        self.transportHost = DjiAppleTransportHost(
            logSubsystem: logSubsystem,
            journal: journal,
            hotspot: owner.host
        )
    }

    public func readSoftAPCredentialsOverBLE(
        camera: DJIDiscoveredCamera,
        isEntryAllowed: @escaping @MainActor () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials {
        let model = CameraModel.resolve(modelId: camera.modelId, name: camera.name)
        let sighting = DjiAppleSighting(
            id: camera.id,
            name: camera.name,
            model: model,
            modelId: camera.modelId
        )
        let reader = DirectBLECredentialReader(
            sighting: sighting,
            discovered: camera,
            host: transportHost,
            isEntryAllowed: isEntryAllowed
        )
        defer { reader.close() }
        return try await reader.readCredentials(progress: progress)
    }

    public func joinTemporaryHotspot(
        ssid: String,
        passphrase: String,
        wpa3: Bool,
        isAllowedToContinue: @escaping @MainActor @Sendable () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPHotspotJoinOutcome {
        guard isAllowedToContinue() else { throw CancellationError() }

        progress("Joining \(ssid) (temporary SoftAP)…")
        do {
            // `persist: false` sets `NEHotspotConfiguration.joinOnce = true` through `hotspotOwner`
            // (serialized, awaiting native completion on cancel, and tracking the owned SSID).
            try await DjiAppleWiFiJoiner.joinCameraAP(
                ssid: ssid,
                passphrase: passphrase,
                wpa3: wpa3,
                knownOtherSSIDs: [],
                persist: false,
                host: transportHost,
                isCurrent: isAllowedToContinue
            )
            let didApply = hotspotOwner.ownedSSID == ssid
            return DirectSoftAPHotspotJoinOutcome(
                localIPv4: DjiAppleWiFiJoiner.cameraLocalIPv4(),
                appliedTemporaryConfiguration: didApply
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as DirectSoftAPError {
            throw failure
        } catch {
            throw DirectSoftAPError.hotspotJoinFailed(error.localizedDescription)
        }
    }

    public func removeTemporaryHotspot(ssid: String) async {
        DjiAppleWiFiJoiner.leave(ssid: ssid, host: transportHost)
    }

    public func currentLocalIPv4Addresses() -> [String] {
        DjiAppleWiFiJoiner.ipv4Addresses()
    }

    public func currentWiFiSSID() async -> String? {
        await DjiAppleWiFiJoiner.currentSSID(host: transportHost)
    }

    public func probeDirectGateway(_ host: String, vendor: DirectSoftAPVendor) async -> Bool {
        guard DjiAppleSharedWiFiPath.validAddress(host) else { return false }
        let port: UInt16 = switch vendor {
        case .djiOsmo: 7001
        case .insta360Luna: 6666
        }
        let localIP = DirectSoftAPRouteResolver.detectRoute(
            localIPv4s: currentLocalIPv4Addresses(),
            preferredVendor: vendor
        )?.localIPv4
        let reachable = await Self.probeTCP(host: host, port: port, localIPv4: localIP)
        if reachable { return true }
        // Some DJI models (e.g. Osmo Nano without tcpPoke) listen on UDP 9004 directly even if
        // TCP 7001 is closed; accept an active 192.168.2.x SoftAP interface for DJI bodies so
        // openDirectDJIDatalink can complete the real UDP 9004 handshake.
        if vendor == .djiOsmo, localIP != nil {
            return true
        }
        return false
    }

    public func openDirectDJIDatalink(
        host remoteHost: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard DjiAppleSharedWiFiPath.validAddress(remoteHost) else {
            throw DJIStationError.invalidHost(remoteHost)
        }
        let isDefaultSoftAP = (remoteHost == CameraSoftAP.host)
        let datalink = DjiAppleDatalink(
            port: UInt16(model.datalinkPort),
            tcpPoke: model.tcpPoke,
            pairingToken: model.pairingToken,
            stationHost: isDefaultSoftAP ? nil : remoteHost,
            stationHotspot: false,
            subscriptionKeys: Commands.subscriptionKeys(for: model),
            host: transportHost
        )

        var latestParameterSets: [UInt8]?
        var handshakeCodec: LiveVideoFrameParser.Codec?
        var handshakeAUs: [[UInt8]] = []
        var handshakeBytes = 0
        var awaitingFreshKeyframeAfterOverflow = false
        let maxHandshakeAUs = 60
        let maxHandshakeBytes = 4 * 1024 * 1024
        datalink.onAccessUnit = { annexB in
            if let detectedCodec = LiveVideoFrameParser.detectCodec(in: annexB) {
                handshakeCodec = detectedCodec
            }
            if let params = LiveVideo.parameterSetAnnexB(annexB) {
                latestParameterSets = params
            }
            let hasKeyframe = LiveVideoFrameParser.containsRandomAccessKeyframe(
                annexB,
                knownCodec: handshakeCodec
            )
            if awaitingFreshKeyframeAfterOverflow {
                guard hasKeyframe else { return }
                awaitingFreshKeyframeAfterOverflow = false
                handshakeAUs.removeAll()
                handshakeBytes = 0
            }
            if handshakeAUs.isEmpty {
                guard latestParameterSets != nil || hasKeyframe else { return }
            }
            if handshakeAUs.count < maxHandshakeAUs && (handshakeBytes + annexB.count) <= maxHandshakeBytes {
                handshakeAUs.append(annexB)
                handshakeBytes += annexB.count
            } else if hasKeyframe && annexB.count <= maxHandshakeBytes {
                handshakeAUs = [annexB]
                handshakeBytes = annexB.count
                awaitingFreshKeyframeAfterOverflow = false
            } else {
                handshakeAUs.removeAll()
                handshakeBytes = 0
                awaitingFreshKeyframeAfterOverflow = true
            }
        }

        if let expectedIdentity, !expectedIdentity.isEmpty {
            do {
                let matched = try await verifyDirectIdentity(
                    datalink: datalink,
                    expectedIdentity: [UInt8](expectedIdentity)
                )
                guard matched else {
                    datalink.onAccessUnit = nil
                    datalink.close()
                    throw DJIStationError.identityMismatch(remoteHost)
                }
                datalink.onStatusFrame = onFrame
                datalink.completeRegistration()
            } catch {
                datalink.onAccessUnit = nil
                datalink.close()
                throw error
            }
        } else {
            datalink.onStatusFrame = onFrame
            do {
                try await datalink.open(identityOnly: false)
            } catch {
                datalink.onAccessUnit = nil
                datalink.close()
                throw error
            }
        }

        var initialAUs: [[UInt8]] = []
        if let params = latestParameterSets {
            initialAUs.append(params)
        }
        initialAUs.append(contentsOf: handshakeAUs)
        return DJIAppleDatalinkHandle(
            host: remoteHost,
            datalink: datalink,
            initialAccessUnits: initialAUs
        )
    }

    @MainActor
    private final class DirectIdentityWaiter {
        private var continuation: CheckedContinuation<[UInt8]?, Never>?
        private var settled = false
        private var buffered: [UInt8]?

        func finish(_ payload: [UInt8]?) {
            guard !settled else { return }
            settled = true
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: payload)
            } else {
                buffered = payload
            }
        }

        func wait(onStart: @MainActor () -> Void) async -> [UInt8]? {
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if settled {
                        cont.resume(returning: buffered)
                    } else {
                        continuation = cont
                        onStart()
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.finish(nil) }
            }
        }
    }

    /// Verifies `07/07` identity over `identityOnly` datalink before forwarding status frames or
    /// calling `completeRegistration()`, rejecting another Osmo body sharing `192.168.2.1`.
    private func verifyDirectIdentity(
        datalink: DjiAppleDatalink,
        expectedIdentity: [UInt8]
    ) async throws -> Bool {
        let waiter = DirectIdentityWaiter()
        datalink.onStatusFrame = { frame in
            if frame.cmdSet == 0x07, frame.cmdId == 0x07 {
                waiter.finish(frame.payload)
            }
        }
        try await datalink.open(identityOnly: true)
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            waiter.finish(nil)
        }
        defer { timeoutTask.cancel() }

        let payload = await waiter.wait {
            _ = datalink.send(Commands.getWifiSsid(id: 0))
        }
        try Task.checkCancellation()
        if payload != expectedIdentity {
            transportHost.journal("direct-softap: 07/07 identity mismatch/timeout on SoftAP reconnect")
        }
        return payload == expectedIdentity
    }

    private static func probeTCP(host: String, port: UInt16, localIPv4: String?) async -> Bool {
        guard !Task.isCancelled, let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let params = NWParameters.tcp
        params.prohibitedInterfaceTypes = [.cellular]
        if let localIPv4 {
            params.requiredLocalEndpoint = .hostPort(host: .init(localIPv4), port: .any)
        }
        let connection = NWConnection(host: .init(host), port: nwPort, using: params)
        connection.start(queue: .global(qos: .utility))
        defer { connection.cancel() }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(900))
        while ContinuousClock.now < deadline && !Task.isCancelled {
            switch connection.state {
            case .ready: return true
            case .failed, .cancelled: return false
            default: break
            }
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return false
            }
        }
        return false
    }
}

/// Self-contained BLE SoftAP credential reader built strictly on OpenCine's `DjiAppleBluetoothLink`
/// and `Commands` (`07/45` pair -> `53/10` wake AP -> `07/07` SSID + `07/0E` passphrase).
/// Never transmits `SHOW` credentials or `StationJoin` frames, checks `isEntryAllowed()` before
/// any AP-mode reset (`07/48 00`), and never logs passphrases.
@MainActor
private final class DirectBLECredentialReader {
    private let sighting: DjiAppleSighting
    private let discovered: DJIDiscoveredCamera
    private let host: DjiAppleTransportHost
    private let isEntryAllowed: @MainActor () -> Bool
    private let ble: DjiAppleBluetoothLink
    private var wakeResponder: DJIPocket4ProWakeResponder?
    private var router: Task<Void, Never>?
    private var keepalive: Task<Void, Never>?
    private var repliesBySeq: [UInt16: Duml.Frame] = [:]
    private var repliesByOpcode: [UInt16: Duml.Frame] = [:]
    private var pendingPairSeqs: Set<UInt16> = []
    private var pairingStarted = false
    private var approved = false
    private var closed = false
    private var connectingBLE = false
    private var connectCancellation: Task<Void, Never>?
    private var sequence: UInt16 = 0x8100

    init(
        sighting: DjiAppleSighting,
        discovered: DJIDiscoveredCamera,
        host: DjiAppleTransportHost,
        isEntryAllowed: @escaping @MainActor () -> Bool
    ) {
        self.sighting = sighting
        self.discovered = discovered
        self.host = host
        self.isEntryAllowed = isEntryAllowed
        self.ble = DjiAppleBluetoothLink(allowsConcurrentCameras: true, host: host)
        if DJIPocket4ProWake.isEligible(camera: discovered),
           DJIPocket4ProWake.isEligible(model: sighting.model, modelId: sighting.modelId)
        {
            self.wakeResponder = DJIPocket4ProWakeResponder(
                model: sighting.model,
                modelId: sighting.modelId
            )
        }
    }

    func readCredentials(
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials {
        guard isEntryAllowed() else { throw CancellationError() }
        let poweredOn = await ble.waitUntilPoweredOn(timeout: .seconds(8))
        try Task.checkCancellation()
        guard isEntryAllowed() else { throw CancellationError() }
        guard poweredOn else {
            throw DirectSoftAPError.bluetoothUnavailable(ble.unavailableReason)
        }

        progress("Connecting to \(sighting.name) over Bluetooth…")
        wakeResponder?.beginPreHandshakeBuffering()
        let frames = ble.frames
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            router = Task { [weak self] in
                started.resume()
                for await frame in frames {
                    guard let self, !Task.isCancelled, !self.closed else { return }
                    self.routeInboundFrame(frame)
                }
            }
        }

        try await connectGATTWithCancellation()
        try Task.checkCancellation()
        guard isEntryAllowed() else { throw CancellationError() }

        if wakeResponder != nil {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { cont.resume() }
            }
            try Task.checkCancellation()
            guard isEntryAllowed() else { throw CancellationError() }
            let earlyReplies = wakeResponder?.completeHandshakeAndDrain { self.send($0) } ?? []
            for reply in earlyReplies {
                host.journal("direct-softap: Pocket 4 Pro wake reply 00/2B seq=\(reply.seq) sent")
            }
        }

        progress("Pairing with \(sighting.name) — tap Accept on camera if prompted…")
        try await pairOverBLE(timeout: 60)
        guard isEntryAllowed() else { throw CancellationError() }

        keepalive = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.closed else { return }
                self.send(Commands.sessionKeepalive(id: self.nextSequence()))
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }

        progress("Waking camera Wi-Fi SoftAP…")
        guard isEntryAllowed() else { throw CancellationError() }
        await wakeAccessPoint()

        progress("Reading camera Wi-Fi details over Bluetooth…")
        do {
            return try await fetchSoftAPCredentials()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Hard safety check: NEVER transmit 07/48 00 (stationMode(false)) if any camera started
            // recording or became uncertain during BLE pairing/query!
            guard isEntryAllowed() else { throw CancellationError() }
            host.journal("direct-softap: BLE Wi-Fi query failed; restoring camera AP mode (07/48 00) and retrying once")
            progress("Switching camera back to direct SoftAP mode…")
            _ = try? await exchange(
                MulticamCommands.stationMode(false, seq: nextSequence()),
                timeout: 6
            )
            try await Task.sleep(for: .seconds(1.5))
            guard isEntryAllowed() else { throw CancellationError() }
            await wakeAccessPoint()
            return try await fetchSoftAPCredentials()
        }
    }

    func close() {
        closed = true
        pairingStarted = false
        pendingPairSeqs.removeAll()
        keepalive?.cancel()
        keepalive = nil
        router?.cancel()
        router = nil
        ble.disconnect()
        repliesBySeq.removeAll()
        repliesByOpcode.removeAll()
    }

    private func connectGATTWithCancellation() async throws {
        connectingBLE = true
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await ble.connect(sighting)
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, self.connectingBLE else { return }
                    self.connectCancellation = Task { await self.ble.disconnectAndWait() }
                }
            }
            connectingBLE = false
        } catch {
            connectingBLE = false
            await connectCancellation?.value
            connectCancellation = nil
            throw error
        }
        await connectCancellation?.value
        connectCancellation = nil
    }

    private func pairOverBLE(timeout: TimeInterval) async throws {
        send(Commands.sessionWake(id: nextSequence()))
        let pairFrame = Commands.setPairingPin(pin: sighting.model.pairingToken, id: nextSequence())
        pendingPairSeqs.insert(pairFrame.seq)
        pairingStarted = true
        send(pairFrame)

        let deadline = Date().addingTimeInterval(timeout)
        while !approved && Date() < deadline {
            try Task.checkCancellation()
            guard !closed, isEntryAllowed() else { throw CancellationError() }
            for seq in pendingPairSeqs {
                if let response = repliesBySeq.removeValue(forKey: seq) {
                    if try MultiviewPairing.acceptsReply(response, sequence: seq) {
                        approved = true
                        break
                    }
                }
            }
            if !approved {
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        guard approved else {
            throw DirectSoftAPError.credentialsUnavailable(
                "Bluetooth pairing timed out on \(sighting.name). Confirm the pairing prompt on the camera screen and try again."
            )
        }
    }

    private func wakeAccessPoint() async {
        let wakeFrame = Commands.session5310(id: nextSequence())
        _ = try? await exchange(wakeFrame, timeout: 2)
        try? await Task.sleep(for: .milliseconds(450))
    }

    private func fetchSoftAPCredentials() async throws -> DirectSoftAPCredentials {
        var verifiedIdentityPayload: [UInt8]?
        var ssid = ""
        if let frame = try? await exchangeWithRetry(
            build: { Commands.getWifiSsid(id: $0) },
            attempts: 3,
            perAttemptTimeout: 3.5
        ) {
            let status = frame.payload.first
            let unpacked = Duml.unpackStatusString(frame.payload).trimmingCharacters(in: .whitespacesAndNewlines)
            if status == 0x00, !unpacked.isEmpty {
                verifiedIdentityPayload = frame.payload
                ssid = unpacked
            }
        }
        if ssid.isEmpty {
            let advertised = sighting.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if CameraSoftAP.isOsmoSoftAPSSID(advertised) {
                ssid = advertised
            }
        }
        guard !ssid.isEmpty else {
            throw DirectSoftAPError.credentialsUnavailable(
                "Could not read \(sighting.name)'s SoftAP Wi-Fi name over Bluetooth."
            )
        }

        let passFrame = try await exchangeWithRetry(
            build: { Commands.getWifiPassword(id: $0) },
            attempts: 3,
            perAttemptTimeout: 3.5
        )
        let passphrase = Duml.unpackStatusString(passFrame.payload)
        guard !passphrase.isEmpty else {
            throw DirectSoftAPError.credentialsUnavailable(
                "Could not read \(sighting.name)'s SoftAP Wi-Fi passphrase over Bluetooth. You can still join \(ssid) in Settings > Wi-Fi and use Manual Join."
            )
        }

        // Security rule: never log the passphrase value — only log SSID and length.
        host.journal("direct-softap: read BLE SoftAP creds ssid=\(ssid) passphraseLen=\(passphrase.count)")
        return DirectSoftAPCredentials(
            ssid: ssid,
            passphrase: passphrase,
            wpa3: sighting.model.wpa3,
            stationIdentity: verifiedIdentityPayload.map { Data($0) }
        )
    }

    private func exchangeWithRetry(
        build: (UInt16) -> Duml.Frame,
        attempts: Int,
        perAttemptTimeout: TimeInterval
    ) async throws -> Duml.Frame {
        var lastError: Error = MultiviewFailure.timeout
        for attempt in 1...max(1, attempts) {
            try Task.checkCancellation()
            guard isEntryAllowed() else { throw CancellationError() }
            do {
                return try await exchange(build(nextSequence()), timeout: perAttemptTimeout)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < attempts {
                    try await Task.sleep(for: .milliseconds(350))
                }
            }
        }
        throw lastError
    }

    private func exchange(_ frame: Duml.Frame, timeout: TimeInterval) async throws -> Duml.Frame {
        try Task.checkCancellation()
        guard !closed, isEntryAllowed() else { throw CancellationError() }
        let opKey = Duml.opcodeKey(set: frame.cmdSet, cmd: frame.cmdId)
        repliesBySeq.removeValue(forKey: frame.seq)
        repliesByOpcode.removeValue(forKey: opKey)
        send(frame)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            try Task.checkCancellation()
            guard !closed, isEntryAllowed() else { throw CancellationError() }
            if let reply = repliesBySeq.removeValue(forKey: frame.seq),
               reply.cmdSet == frame.cmdSet,
               reply.cmdId == frame.cmdId
            {
                repliesByOpcode.removeValue(forKey: opKey)
                return reply
            }
            if let reply = repliesByOpcode.removeValue(forKey: opKey) {
                return reply
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw MultiviewFailure.timeout
    }

    private func routeInboundFrame(_ frame: Duml.Frame) {
        if let reply = wakeResponder?.handleIncomingFrame(frame, send: { self.send($0) }) {
            host.journal("direct-softap: Pocket 4 Pro wake reply 00/2B seq=\(reply.seq) sent")
            if pairingStarted, !approved {
                let retry = Commands.setPairingPin(
                    pin: sighting.model.pairingToken,
                    id: nextSequence()
                )
                pendingPairSeqs.insert(retry.seq)
                send(retry)
            }
        }
        if let wakeResponder, !wakeResponder.isHandshakeReady {
            return
        }
        if frame.cmdSet == 0x07, frame.cmdId == 0x46, frame.flags & 0x80 == 0 {
            send(Commands.pairApprovalAck(seq: frame.seq))
            approved = true
            return
        }
        if frame.flags & 0x80 != 0 {
            if repliesBySeq.count > 128 { repliesBySeq.removeAll() }
            repliesBySeq[frame.seq] = frame
            let opKey = Duml.opcodeKey(set: frame.cmdSet, cmd: frame.cmdId)
            repliesByOpcode[opKey] = frame
        }
    }

    private func nextSequence() -> UInt16 {
        sequence &+= 1
        return sequence
    }

    private func send(_ frame: Duml.Frame) {
        guard !closed else { return }
        ble.send(frame)
    }
}
#endif
