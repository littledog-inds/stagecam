import CryptoKit
import Foundation
import Observation
import OpenCineCore
import OpenCineDJI
#if os(iOS)
import CoreLocation
import NetworkExtension
#endif

// MARK: - Per-SSID Keychain Credential Vault

/// Errors raised by `WiFiSSIDCredentialVault`. Never include passphrases in error descriptions.
public enum CurrentWiFiVaultError: Error, Equatable, LocalizedError, Sendable {
    case invalidSSID
    case secretStoreFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSSID:
            "Wi-Fi network name (SSID) cannot be empty, whitespace-only, or contain control characters."
        case .secretStoreFailed(let detail):
            "Keychain access failed: \(detail)"
        }
    }
}

/// Per-SSID Keychain credential vault strictly isolated from `StageControllerStore.showPasswordAccount`
/// (`"show-network-password"`).
///
/// Security invariants:
/// - Keychain accounts use `stagecam.wifi.ssid.<sha256-hex>` over the exact validated UTF-8 SSID
///   bytes so arbitrary SSIDs (including leading/trailing spaces, colons, Unicode, punctuation)
///   never collide, never conflict with `SHOW` or phone-node accounts, and never expose raw SSID
///   strings in Keychain account metadata.
/// - Passphrases are NEVER logged, embedded in errors, or stored in `UserDefaults` or `show-kit.json`.
public struct WiFiSSIDCredentialVault: Sendable {
    public static let accountPrefix = "stagecam.wifi.ssid."

    private let secrets: any SecretStore

    public init(secrets: any SecretStore = KeychainSecretStore()) {
        self.secrets = secrets
    }

    /// Validates an SSID while preserving its exact UTF-8 bytes (including intentional leading or
    /// trailing spaces) so distinct 802.11 SSIDs never collide in Keychain or change on the wire.
    /// Rejects empty, whitespace-only, and ASCII control-character (`< 0x20`, `0x7F`) strings.
    public static func normalizeSSID(_ raw: String) -> String? {
        guard !raw.isEmpty,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }
        let containsControl = raw.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F
        }
        guard !containsControl else { return nil }
        return raw
    }

    /// Deterministic Keychain account identifier for `rawSSID`, strictly disjoint from
    /// `StageControllerStore.showPasswordAccount` and phone-node auth accounts.
    public static func accountKey(forSSID rawSSID: String) -> String? {
        guard let validated = normalizeSSID(rawSSID) else { return nil }
        let digest = SHA256.hash(data: Data(validated.utf8))
        let hex = digest.map { byte in
            let hi = byte >> 4
            let lo = byte & 0x0F
            let chars: [UInt8] = [
                hi < 10 ? (0x30 + hi) : (0x61 + hi - 10),
                lo < 10 ? (0x30 + lo) : (0x61 + lo - 10),
            ]
            return String(decoding: chars, as: UTF8.self)
        }.joined()
        return "\(accountPrefix)\(hex)"
    }

    /// Reads the saved Wi-Fi passphrase for `ssid`, or `nil` if none is stored in the vault.
    public func readPassword(forSSID ssid: String) throws -> String? {
        guard let key = Self.accountKey(forSSID: ssid) else {
            throw CurrentWiFiVaultError.invalidSSID
        }
        do {
            return try secrets.readSecret(account: key)
        } catch {
            throw CurrentWiFiVaultError.secretStoreFailed(error.localizedDescription)
        }
    }

    /// Saves or updates `password` for `ssid` in the per-SSID Keychain vault.
    /// Never modifies `StageControllerStore.showPasswordAccount`.
    public func savePassword(_ password: String, forSSID ssid: String) throws {
        guard let key = Self.accountKey(forSSID: ssid) else {
            throw CurrentWiFiVaultError.invalidSSID
        }
        do {
            try secrets.writeSecret(password, account: key)
        } catch {
            throw CurrentWiFiVaultError.secretStoreFailed(
                Self.redactSecret(password, in: error.localizedDescription)
            )
        }
    }

    /// Removes the saved passphrase for `ssid` from the per-SSID Keychain vault.
    public func deletePassword(forSSID ssid: String) throws {
        guard let key = Self.accountKey(forSSID: ssid) else {
            throw CurrentWiFiVaultError.invalidSSID
        }
        do {
            try secrets.deleteSecret(account: key)
        } catch {
            throw CurrentWiFiVaultError.secretStoreFailed(error.localizedDescription)
        }
    }

    /// Returns `true` when the per-SSID vault already contains a stored entry for `ssid`.
    public func hasSavedPassword(forSSID ssid: String) -> Bool {
        (try? readPassword(forSSID: ssid)) != nil
    }

    /// Scrubs any accidental occurrence of `secret` from a diagnostic or error string.
    public static func redactSecret(_ secret: String, in message: String) -> String {
        guard !secret.isEmpty else { return message }
        return message.replacingOccurrences(of: secret, with: "<redacted>")
    }
}

// MARK: - Current Wi-Fi Detection Seam

/// Wi-Fi frequency band metadata when known.
public enum WiFiFrequencyBand: String, Equatable, Hashable, Sendable {
    case band2_4GHz
    case band5GHz
    case band6GHz
    case unknown
}

/// Platform-neutral When-In-Use Location authorization snapshot used solely to explain why
/// `NEHotspotNetwork.fetchCurrent()` may return `nil` on iOS.
public enum CurrentWiFiLocationAuthorization: String, Equatable, Hashable, Sendable {
    case authorizedWhenInUse
    case authorizedAlways
    case notDetermined
    case denied
    case restricted
    case unavailable

    public var permitsWiFiSSIDRead: Bool {
        switch self {
        case .authorizedWhenInUse, .authorizedAlways: true
        case .notDetermined, .denied, .restricted, .unavailable: false
        }
    }

    public var canRequestWhenInUse: Bool {
        self == .notDetermined
    }
}

/// Snapshot of the controller's active local Wi-Fi network from `NEHotspotNetwork.fetchCurrent()`
/// and `DJILANInterfacePicker`.
public struct CurrentWiFiNetworkInfo: Equatable, Hashable, Sendable {
    public let ssid: String?
    public let localRoute: DJILANRoute?
    public let localIPv4: String?
    public let channel: Int?
    public let band: WiFiFrequencyBand
    public let locationAuthorization: CurrentWiFiLocationAuthorization
    public let ssidUnavailableReason: String?

    public init(
        ssid: String?,
        localRoute: DJILANRoute? = nil,
        localIPv4: String? = nil,
        channel: Int? = nil,
        band: WiFiFrequencyBand = .unknown,
        locationAuthorization: CurrentWiFiLocationAuthorization = .unavailable,
        ssidUnavailableReason: String? = nil
    ) {
        self.ssid = ssid.flatMap { WiFiSSIDCredentialVault.normalizeSSID($0) }
        self.localRoute = localRoute
        let resolvedIP = localRoute?.ipv4 ?? localIPv4?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localIPv4 = (resolvedIP?.isEmpty == false) ? resolvedIP : nil
        self.channel = channel
        self.band = band
        self.locationAuthorization = locationAuthorization
        self.ssidUnavailableReason = ssidUnavailableReason
    }

    /// `true` when an active private/local Wi-Fi IPv4 route exists (strictly `false` on
    /// cellular-only, Wi-Fi off, loopback, or link-local `169.254/16`).
    public var hasActiveLocalWiFi: Bool {
        if let localRoute {
            // On iOS/macOS, en0 is the Wi-Fi interface; accept non-en0 only when backed by a real detected Wi-Fi SSID.
            if localRoute.interfaceName == "en0" || ssid != nil {
                return true
            }
            return false
        }
        guard let ip = localIPv4,
              let parsed = DJILANInterfacePicker.parseIPv4(ip),
              !DJILANInterfacePicker.isLinkLocal(parsed),
              StationSubnet.validAddress(ip),
              ShowSubnetAudit.ipv4Slash24Prefix(ip) != nil
        else {
            return false
        }
        return true
    }

    /// `true` when `channel` falls in the 5 GHz UNII-2 / UNII-2 Extended DFS range (channels 52–144).
    public var is5GHzDFSChannel: Bool {
        guard let channel else { return false }
        return (52...144).contains(channel)
    }

    /// Returns `true` when `host` belongs to this controller's active local subnet.
    public func containsHostOnCurrentSubnet(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard StationSubnet.validAddress(trimmed) else { return false }
        if let localRoute {
            return localRoute.contains(host: trimmed)
        }
        guard let localIPv4,
              let localPrefix = ShowSubnetAudit.ipv4Slash24Prefix(localIPv4),
              let hostPrefix = ShowSubnetAudit.ipv4Slash24Prefix(trimmed)
        else {
            return false
        }
        return localPrefix == hostPrefix
    }

    /// `/24` prefix or CIDR summary for UI display.
    public var subnetSummary: String? {
        if let localRoute {
            return "\(localRoute.ipv4) (\(localRoute.subnetKey))"
        }
        return localIPv4
    }
}

/// Testable seam wrapping `NEHotspotNetwork.fetchCurrent()`, `DJILANInterfacePicker`, and
/// When-In-Use Location permission status without requiring physical hardware in unit tests.
@MainActor
public protocol CurrentWiFiNetworkProvider: AnyObject {
    var onAuthorizationChanged: (@MainActor () -> Void)? { get set }
    func fetchCurrentNetwork() async -> CurrentWiFiNetworkInfo
    func requestLocationPermissionForSSIDIfNeeded()
}

/// Platform fallback for macOS host `swift test` runs when no mock provider is injected.
@MainActor
public final class UnavailableCurrentWiFiNetworkProvider: CurrentWiFiNetworkProvider {
    public var onAuthorizationChanged: (@MainActor () -> Void)?
    private let localIPProvider: @MainActor () -> String?

    public init(localIPProvider: @escaping @MainActor () -> String? = { nil }) {
        self.localIPProvider = localIPProvider
    }

    public func fetchCurrentNetwork() async -> CurrentWiFiNetworkInfo {
        let ip = localIPProvider()
        return CurrentWiFiNetworkInfo(
            ssid: nil,
            localRoute: nil,
            localIPv4: ip,
            locationAuthorization: .unavailable,
            ssidUnavailableReason: ip == nil
                ? "No active local Wi-Fi network detected."
                : "Automatic Wi-Fi SSID detection requires iOS with Location permission. Enter the SSID manually."
        )
    }

    public func requestLocationPermissionForSSIDIfNeeded() {}
}

#if os(iOS)
/// Real iOS `CurrentWiFiNetworkProvider` combining `NEHotspotNetwork.fetchCurrent()`,
/// `DJILANInterfacePicker.currentStationRoutes()` (strictly checking Wi-Fi `en0` so USB-C Ethernet
/// with Wi-Fi off is never mistaken for an active Wi-Fi network), and strictly on-demand
/// `CLLocationManager` When-In-Use authorization (never starts GPS updates or logs coordinates).
@MainActor
public final class AppleCurrentWiFiNetworkProvider: NSObject, CurrentWiFiNetworkProvider {
    public var onAuthorizationChanged: (@MainActor () -> Void)?
    private var locationManager: CLLocationManager?

    public override init() {
        super.init()
    }

    public func fetchCurrentNetwork() async -> CurrentWiFiNetworkInfo {
        let stationRoutes = DJILANInterfacePicker.currentStationRoutes()
        let auth = currentLocationAuthorization()
        let detectedSSID = await Self.fetchCurrentHotspotSSID()

        // Strictly require Wi-Fi (`en0`), or a route explicitly corroborated by NEHotspotNetwork.
        let wifiRoute: DJILANRoute? = stationRoutes.first(where: { $0.interfaceName == "en0" })
            ?? (detectedSSID != nil ? stationRoutes.first : nil)

        guard let route = wifiRoute else {
            return CurrentWiFiNetworkInfo(
                ssid: nil,
                localRoute: nil,
                localIPv4: nil,
                locationAuthorization: auth,
                ssidUnavailableReason: "No active local Wi-Fi network detected. Connect this device to a Wi-Fi router in Settings > Wi-Fi."
            )
        }

        let unavailableReason: String?
        if detectedSSID != nil {
            unavailableReason = nil
        } else {
            switch auth {
            case .notDetermined:
                unavailableReason = "Allow When-In-Use Location access to auto-detect the current Wi-Fi name, or enter the SSID manually below."
            case .denied, .restricted:
                unavailableReason = "Location permission is off, so iOS hides the current Wi-Fi name. Enable Location (While Using) in Settings or enter the SSID manually below."
            case .authorizedWhenInUse, .authorizedAlways, .unavailable:
                unavailableReason = "iOS did not report a Wi-Fi SSID for \(route.interfaceName) (\(route.ipv4)). Enter the Wi-Fi network name manually below."
            }
        }

        return CurrentWiFiNetworkInfo(
            ssid: detectedSSID,
            localRoute: route,
            localIPv4: route.ipv4,
            channel: nil,
            band: .unknown,
            locationAuthorization: auth,
            ssidUnavailableReason: unavailableReason
        )
    }

    public func requestLocationPermissionForSSIDIfNeeded() {
        let manager = ensureLocationManager()
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    private func ensureLocationManager() -> CLLocationManager {
        if let locationManager {
            return locationManager
        }
        let created = CLLocationManager()
        created.delegate = self
        locationManager = created
        return created
    }

    private func currentLocationAuthorization() -> CurrentWiFiLocationAuthorization {
        let status = ensureLocationManager().authorizationStatus
        switch status {
        case .authorizedWhenInUse: return .authorizedWhenInUse
        case .authorizedAlways: return .authorizedAlways
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .unavailable
        }
    }

    nonisolated private static func fetchCurrentHotspotSSID() async -> String? {
        #if targetEnvironment(simulator)
        return nil
        #else
        await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { network in
                let raw = network?.ssid
                let validated = raw.flatMap { WiFiSSIDCredentialVault.normalizeSSID($0) }
                continuation.resume(returning: validated)
            }
        }
        #endif
    }
}

extension AppleCurrentWiFiNetworkProvider: CLLocationManagerDelegate {
    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            self?.onAuthorizationChanged?()
        }
    }
}
#endif

// MARK: - Pre-Flight Policy, Hard Blockers & Warnings

/// Minimal per-camera snapshot evaluated for current-Wi-Fi pre-flight safety and warnings.
public struct CurrentWiFiCameraPreFlightSnapshot: Equatable, Hashable, Sendable {
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let modelId: Int?
    public let family: CameraFamily
    public let isConnected: Bool
    public let connectedHost: String?
    public let lastKnownHost: String?
    public let recording: RecordingState
    public let isCommandInFlight: Bool
    public let hasBLEIdentifier: Bool

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        modelId: Int? = nil,
        family: CameraFamily = .djiStation,
        isConnected: Bool,
        connectedHost: String? = nil,
        lastKnownHost: String? = nil,
        recording: RecordingState,
        isCommandInFlight: Bool = false,
        hasBLEIdentifier: Bool = false
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.modelId = modelId
        self.family = family
        self.isConnected = isConnected
        self.connectedHost = connectedHost
        self.lastKnownHost = lastKnownHost
        self.recording = recording
        self.isCommandInFlight = isCommandInFlight
        self.hasBLEIdentifier = hasBLEIdentifier
    }
}

/// Hard safety refusal preventing Bring-All-to-Current-Wi-Fi commissioning.
public enum CurrentWiFiCommissionBlockReason: Equatable, Hashable, LocalizedError, Sendable {
    case recordingInProgress(cameraNames: [String])
    case recordingStateUnknown(cameraNames: [String])
    case commandInFlight(cameraNames: [String])
    case groupCommandInFlight
    case directSoftAPActive
    case commissioningInProgress
    case noLocalWiFi

    public var errorDescription: String? {
        switch self {
        case .recordingInProgress(let names):
            let list = names.joined(separator: ", ")
            return "Bringing cameras to Wi-Fi is locked while recording (\(list)). Stop all cameras first — commissioning is pre-roll only."
        case .recordingStateUnknown(let names):
            let list = names.joined(separator: ", ")
            return "Bringing cameras to Wi-Fi is locked because recording state is unknown (\(list)). Wait for confirmed STOPPED telemetry first."
        case .commandInFlight(let names):
            let list = names.joined(separator: ", ")
            return "Wait for in-flight camera commands to finish (\(list)) before commissioning."
        case .groupCommandInFlight:
            return "Wait for the active group recording command to finish before commissioning."
        case .directSoftAPActive:
            return "Disconnect Direct Camera Wi-Fi (SoftAP) before bringing cameras onto a station Wi-Fi network."
        case .commissioningInProgress:
            return "Another camera connection or Bluetooth commissioning flow is already in progress."
        case .noLocalWiFi:
            return "No active local Wi-Fi network detected (cellular-only or Wi-Fi off). Connect this device to a local Wi-Fi router first."
        }
    }
}

/// Non-blocking pre-flight or post-join advisory warning shown to the operator.
public enum CurrentWiFiPreFlightWarning: Equatable, Hashable, Identifiable, Sendable {
    case pocket4ProDFSChannel(channel: Int?, cameraNames: [String])
    case osmoNano5GHzBand(cameraNames: [String])
    case clientIsolationSuspected(detail: String)
    case subnetDiffersFromSavedShow(localIP: String, localPrefix: String, expectedPrefix: String, showSSID: String)
    case ssidAutoDetectionUnavailable(reason: String, canRequestLocationPermission: Bool)
    case localNetworkPermissionDenied

    public var id: String {
        switch self {
        case .pocket4ProDFSChannel(let channel, _):
            "pocket4pro-dfs-\(channel.map(String.init) ?? "advisory")"
        case .osmoNano5GHzBand:
            "osmo-nano-5ghz"
        case .clientIsolationSuspected:
            "client-isolation"
        case .subnetDiffersFromSavedShow:
            "subnet-differs-show"
        case .ssidAutoDetectionUnavailable:
            "ssid-unavailable"
        case .localNetworkPermissionDenied:
            "local-network-denied"
        }
    }

    public var title: String {
        switch self {
        case .pocket4ProDFSChannel(let channel, _):
            if let channel {
                "5 GHz DFS Channel (\(channel)) Risk for Pocket 4 Pro"
            } else {
                "5 GHz DFS Channel Advisory (Pocket 4 Pro)"
            }
        case .osmoNano5GHzBand:
            "5 GHz Band 4 Requirement (Osmo Nano)"
        case .clientIsolationSuspected:
            "Possible Guest Wi-Fi / Client Isolation"
        case .subnetDiffersFromSavedShow:
            "Different Subnet From Saved SHOW Kit"
        case .ssidAutoDetectionUnavailable:
            "Wi-Fi Name Not Auto-Detected"
        case .localNetworkPermissionDenied:
            "Local Network Access Denied"
        }
    }

    public var message: String {
        switch self {
        case .pocket4ProDFSChannel(let channel, let names):
            let camList = names.joined(separator: ", ")
            if let channel {
                return "\(camList): this router is on 5 GHz DFS channel \(channel). Osmo Pocket 4 Pro may fail to join or drop on DFS channels (52–144); switch the router to channels 36–48 or 149–165."
            }
            return "\(camList): iOS does not expose router channel numbers. On unfamiliar routers, ensure 5 GHz is set to a non-DFS channel (36–48 or 149–165) so Osmo Pocket 4 Pro joins reliably."
        case .osmoNano5GHzBand(let names):
            let camList = names.joined(separator: ", ")
            return "\(camList): Osmo Nano requires 5 GHz Band 4 (5.725–5.850 GHz, channels 149–165) or 2.4 GHz."
        case .clientIsolationSuspected(let detail):
            return detail
        case .subnetDiffersFromSavedShow(let localIP, _, let expectedPrefix, let showSSID):
            let showName = showSSID.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = showName.isEmpty ? "saved show Wi-Fi" : showName
            return "This device is on \(localIP), while cameras last connected on \(expectedPrefix).x (\(label)). Your saved SHOW profile will stay untouched unless you opt in below."
        case .ssidAutoDetectionUnavailable(let reason, _):
            return reason
        case .localNetworkPermissionDenied:
            return DJIStationError.localNetworkDenied.localizedDescription
        }
    }
}

/// Pure, deterministic safety and pre-flight advisory policy for Bring-All-to-Current-Wi-Fi.
public enum CurrentWiFiCommissionPolicy: Sendable {
    private static let guestSSIDKeywords: [String] = [
        "guest", "visitor", "public", "lobby", "hotel", "airport", "captive", "free wifi", "free-wifi", "free_wifi"
    ]

    /// Evaluates hard blockers in priority order. Returns `nil` only when commissioning is safe to run.
    public static func blockReason(
        networkInfo: CurrentWiFiNetworkInfo,
        hasLocalStationIP: Bool = true,
        cameras: [CurrentWiFiCameraPreFlightSnapshot],
        isGroupCommandInFlight: Bool = false,
        isDirectSoftAPActiveOrBusy: Bool = false,
        isCommissioningInProgress: Bool = false
    ) -> CurrentWiFiCommissionBlockReason? {
        var recordingNames: [String] = []
        var unknownNames: [String] = []
        var busyNames: [String] = []
        for cam in cameras {
            if cam.recording.isConfirmedRecording {
                recordingNames.append(cam.nickname)
            } else if cam.isConnected && cam.recording == .unknown {
                unknownNames.append(cam.nickname)
            } else if cam.isCommandInFlight {
                busyNames.append(cam.nickname)
            }
        }
        if !recordingNames.isEmpty {
            return .recordingInProgress(cameraNames: recordingNames)
        }
        if isDirectSoftAPActiveOrBusy {
            return .directSoftAPActive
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
        if !networkInfo.hasActiveLocalWiFi || !hasLocalStationIP {
            return .noLocalWiFi
        }
        return nil
    }

    /// Evaluates non-blocking pre-flight and post-join warnings.
    public static func warnings(
        networkInfo: CurrentWiFiNetworkInfo,
        targetSSID: String?,
        savedShowSSID: String,
        cameras: [CurrentWiFiCameraPreFlightSnapshot],
        discoveredCameras: [DJIDiscoveredCamera] = [],
        postJoinUnreachableCount: Int = 0,
        sawLocalNetworkDenied: Bool = false
    ) -> [CurrentWiFiPreFlightWarning] {
        var result: [CurrentWiFiPreFlightWarning] = []
        let effectiveSSID = targetSSID.flatMap { WiFiSSIDCredentialVault.normalizeSSID($0) } ?? networkInfo.ssid
        let normalizedShowSSID = WiFiSSIDCredentialVault.normalizeSSID(savedShowSSID)
        let isUnfamiliarRouter: Bool = {
            guard let effectiveSSID else { return true }
            guard let normalizedShowSSID else { return true }
            return effectiveSSID != normalizedShowSSID
        }()

        if sawLocalNetworkDenied {
            result.append(.localNetworkPermissionDenied)
        }

        if networkInfo.hasActiveLocalWiFi, networkInfo.ssid == nil,
           let reason = networkInfo.ssidUnavailableReason, !reason.isEmpty
        {
            result.append(
                .ssidAutoDetectionUnavailable(
                    reason: reason,
                    canRequestLocationPermission: networkInfo.locationAuthorization.canRequestWhenInUse
                )
            )
        }

        let subnetAudit = ShowSubnetAudit.evaluate(
            localStationIP: networkInfo.localIPv4,
            cameras: cameras.map {
                SubnetCameraHost(
                    lastKnownHost: $0.lastKnownHost,
                    isConnected: $0.isConnected && ($0.connectedHost.map { networkInfo.containsHostOnCurrentSubnet($0) } ?? false)
                )
            }
        )
        if case .subnetMismatch(let localIP, let localPrefix, let expectedPrefix) = subnetAudit {
            result.append(
                .subnetDiffersFromSavedShow(
                    localIP: localIP,
                    localPrefix: localPrefix,
                    expectedPrefix: expectedPrefix,
                    showSSID: savedShowSSID
                )
            )
        }

        let pocket4ProNames = matchingCameraNames(
            cameras: cameras,
            discoveredCameras: discoveredCameras,
            predicate: isPocket4Pro(modelId:modelName:)
        )
        if !pocket4ProNames.isEmpty {
            if networkInfo.is5GHzDFSChannel {
                result.append(.pocket4ProDFSChannel(channel: networkInfo.channel, cameraNames: pocket4ProNames))
            } else if isUnfamiliarRouter && networkInfo.channel == nil {
                result.append(.pocket4ProDFSChannel(channel: nil, cameraNames: pocket4ProNames))
            }
        }

        let nanoNames = matchingCameraNames(
            cameras: cameras,
            discoveredCameras: discoveredCameras,
            predicate: isOsmoNano(modelId:modelName:)
        )
        if !nanoNames.isEmpty && isUnfamiliarRouter {
            result.append(.osmoNano5GHzBand(cameraNames: nanoNames))
        }

        if postJoinUnreachableCount > 0 {
            let plural = postJoinUnreachableCount == 1 ? "camera" : "cameras"
            let subnetHint = networkInfo.localIPv4.flatMap(ShowSubnetAudit.ipv4Slash24Prefix).map { "\($0).x" } ?? "this Wi-Fi subnet"
            result.append(
                .clientIsolationSuspected(
                    detail: "\(postJoinUnreachableCount) \(plural) joined Wi-Fi over Bluetooth, but zero camera hosts answered on \(subnetHint). This router may have AP Client Isolation (Guest Wi-Fi) enabled, blocking iPad-to-camera traffic."
                )
            )
        } else if let effectiveSSID, isLikelyGuestOrIsolatedSSID(effectiveSSID) {
            result.append(
                .clientIsolationSuspected(
                    detail: "\"\(effectiveSSID)\" looks like a guest or public Wi-Fi network. Guest networks often enable AP Client Isolation, which blocks iPad-to-camera control after cameras join."
                )
            )
        }

        return result
    }

    public static func isPocket4Pro(modelId: Int?, modelName: String) -> Bool {
        if modelId == DJIPocket4ProWake.pocket4ProModelID {
            return true
        }
        let lower = modelName.lowercased()
        return lower.contains("pocket 4 pro") || lower.contains("pocket4p")
    }

    public static func isOsmoNano(modelId: Int?, modelName: String) -> Bool {
        if modelId == 0x0019 {
            return true
        }
        return modelName.lowercased().contains("nano")
    }

    public static func isLikelyGuestOrIsolatedSSID(_ ssid: String) -> Bool {
        let lower = ssid.lowercased()
        return guestSSIDKeywords.contains { lower.contains($0) }
    }

    private static func matchingCameraNames(
        cameras: [CurrentWiFiCameraPreFlightSnapshot],
        discoveredCameras: [DJIDiscoveredCamera],
        predicate: (Int?, String) -> Bool
    ) -> [String] {
        var names: [String] = []
        var seenLower: Set<String> = []
        for cam in cameras where predicate(cam.modelId, cam.modelName) {
            let key = cam.nickname.lowercased()
            if seenLower.insert(key).inserted {
                names.append(cam.nickname)
            }
        }
        for found in discoveredCameras where predicate(found.modelId, found.modelName) || predicate(found.modelId, found.name) {
            let key = found.name.lowercased()
            if seenLower.insert(key).inserted {
                names.append(found.name)
            }
        }
        return names
    }
}

// MARK: - Structured Per-Camera Results & Live Progress

/// Terminal per-camera outcome for one Bring-All-to-Current-Wi-Fi run.
public enum CurrentWiFiCameraOutcome: Equatable, Hashable, Sendable {
    case alreadyOnCurrentLAN(host: String)
    case commissioned(host: String?)
    case skippedRecording
    case skippedUnsupported(String)
    case cancelled
    case failed(String)

    public var isSuccess: Bool {
        switch self {
        case .alreadyOnCurrentLAN, .commissioned: true
        case .skippedRecording, .skippedUnsupported, .cancelled, .failed: false
        }
    }
}

/// Live stage displayed for one camera row while commissioning runs.
public enum CurrentWiFiCameraPhase: Equatable, Hashable, Sendable {
    case pending
    case checkingLAN
    case waitingForBluetooth
    case commissioningBLE(detail: String)
    case finished(CurrentWiFiCameraOutcome)
}

/// Identifiable per-camera progress item tracked by `BringAllToCurrentWiFiCoordinator`.
public struct CurrentWiFiCameraProgress: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let nickname: String
    public let modelName: String
    public var phase: CurrentWiFiCameraPhase

    public init(id: UUID, nickname: String, modelName: String, phase: CurrentWiFiCameraPhase) {
        self.id = id
        self.nickname = nickname
        self.modelName = modelName
        self.phase = phase
    }

    public var outcome: CurrentWiFiCameraOutcome? {
        if case .finished(let outcome) = phase { return outcome }
        return nil
    }
}

/// Terminal per-camera result included in `CurrentWiFiCommissionReport`.
public struct CurrentWiFiCameraResult: Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let nickname: String
    public let modelName: String
    public let outcome: CurrentWiFiCameraOutcome

    public init(id: UUID, nickname: String, modelName: String, outcome: CurrentWiFiCameraOutcome) {
        self.id = id
        self.nickname = nickname
        self.modelName = modelName
        self.outcome = outcome
    }
}

/// Structured summary of one Bring-All-to-Current-Wi-Fi run.
public struct CurrentWiFiCommissionReport: Equatable, Hashable, Sendable {
    public let targetSSID: String
    public let localIPv4: String?
    public let savedAsDefaultShowWiFi: Bool
    public let wasCancelledByUser: Bool
    public let wasCancelledForRecording: Bool
    public let results: [CurrentWiFiCameraResult]
    public let warnings: [CurrentWiFiPreFlightWarning]
    public let completedAt: Date

    public init(
        targetSSID: String,
        localIPv4: String?,
        savedAsDefaultShowWiFi: Bool,
        wasCancelledByUser: Bool = false,
        wasCancelledForRecording: Bool = false,
        results: [CurrentWiFiCameraResult],
        warnings: [CurrentWiFiPreFlightWarning],
        completedAt: Date
    ) {
        self.targetSSID = targetSSID
        self.localIPv4 = localIPv4
        self.savedAsDefaultShowWiFi = savedAsDefaultShowWiFi
        self.wasCancelledByUser = wasCancelledByUser
        self.wasCancelledForRecording = wasCancelledForRecording
        self.results = results
        self.warnings = warnings
        self.completedAt = completedAt
    }

    public var isCancelled: Bool {
        wasCancelledByUser || wasCancelledForRecording
    }

    public var alreadyOnLANCount: Int {
        results.filter {
            if case .alreadyOnCurrentLAN = $0.outcome { return true }
            return false
        }.count
    }

    public var commissionedCount: Int {
        results.filter {
            if case .commissioned = $0.outcome { return true }
            return false
        }.count
    }

    public var skippedCount: Int {
        results.filter {
            switch $0.outcome {
            case .skippedRecording, .skippedUnsupported: true
            case .alreadyOnCurrentLAN, .commissioned, .cancelled, .failed: false
            }
        }.count
    }

    public var cancelledCount: Int {
        results.filter { $0.outcome == .cancelled }.count
    }

    public var failedCount: Int {
        results.filter {
            if case .failed = $0.outcome { return true }
            return false
        }.count
    }

    public var summaryText: String {
        if results.isEmpty {
            return "No saved or selected BLE cameras found to bring to \(targetSSID)."
        }
        var parts: [String] = []
        if commissionedCount > 0 {
            parts.append("\(commissionedCount) joined \(targetSSID)")
        }
        if alreadyOnLANCount > 0 {
            parts.append("\(alreadyOnLANCount) already on LAN")
        }
        if cancelledCount > 0 {
            parts.append("\(cancelledCount) cancelled")
        }
        if skippedCount > 0 {
            parts.append("\(skippedCount) skipped")
        }
        if failedCount > 0 {
            parts.append("\(failedCount) failed")
        }
        let body = parts.joined(separator: " · ")
        if wasCancelledForRecording {
            return "Stopped for recording — \(body)"
        }
        if wasCancelledByUser {
            return "Cancelled — \(body)"
        }
        return body
    }
}

// MARK: - Smart Commissioning Orchestrator

/// Orchestrates "Bring All Cameras to Current Wi-Fi" with:
/// - Per-SSID Keychain vault lookup/save (strictly separated from saved `SHOW` credentials).
/// - Hard pre-flight & mid-flight refusals while ANY camera is recording, connected-unknown,
///   in transitional `02/80` states, in Direct SoftAP mode, or without active local Wi-Fi.
/// - Warm-LAN fast-path reuse (zero redundant BLE traffic for cameras already on the current subnet).
/// - Serialized BLE commissioning (`07/47` + `07/48` via `BluetoothSerialGate`) for remaining DJI cameras.
@MainActor
@Observable
public final class BringAllToCurrentWiFiCoordinator {
    public enum RunState: Equatable, Sendable {
        case idle
        case refreshingNetwork
        case running(targetSSID: String, detail: String)
        case completed(CurrentWiFiCommissionReport)
        case cancelled(CurrentWiFiCommissionReport)
        case refused(CurrentWiFiCommissionBlockReason)
        case failed(String)

        public var isBusy: Bool {
            switch self {
            case .running: true
            case .idle, .refreshingNetwork, .completed, .cancelled, .refused, .failed: false
            }
        }
    }

    private enum TargetKind {
        case savedKit(KitCamera)
        case discoveredBLE(DJIDiscoveredCamera)

        var id: UUID {
            switch self {
            case .savedKit(let cam): cam.id
            case .discoveredBLE(let cam): cam.id
            }
        }

        var nickname: String {
            switch self {
            case .savedKit(let cam): cam.nickname
            case .discoveredBLE(let cam): cam.name
            }
        }

        var modelName: String {
            switch self {
            case .savedKit(let cam): cam.modelName
            case .discoveredBLE(let cam): cam.modelName
            }
        }
    }

    private enum AbortError: Error {
        case blocked(CurrentWiFiCommissionBlockReason)
        case networkChanged(String)
    }

    public private(set) var state: RunState = .idle
    public private(set) var currentNetwork: CurrentWiFiNetworkInfo?
    public private(set) var preFlightWarnings: [CurrentWiFiPreFlightWarning] = []
    public private(set) var cameraProgress: [CurrentWiFiCameraProgress] = []
    public private(set) var lastReport: CurrentWiFiCommissionReport?

    @ObservationIgnored public let vault: WiFiSSIDCredentialVault
    @ObservationIgnored private let networkProvider: any CurrentWiFiNetworkProvider
    @ObservationIgnored private let transport: any DJIStationTransport
    @ObservationIgnored private let bluetoothGate: BluetoothSerialGate
    @ObservationIgnored private let localStationIPProvider: (@MainActor () -> String?)?
    @ObservationIgnored private let savedShowSSIDProvider: @MainActor () -> String
    @ObservationIgnored private let kitCamerasProvider: @MainActor () -> [KitCamera]
    @ObservationIgnored private let discoveredCamerasProvider: @MainActor () -> [DJIDiscoveredCamera]
    @ObservationIgnored private let djiSessionProvider: @MainActor (UUID) -> DJIStationSession?
    @ObservationIgnored private let phoneSessionProvider: @MainActor (UUID) -> PhoneCameraSession?
    @ObservationIgnored private let safetySnapshotsProvider: @MainActor () -> [CurrentWiFiCameraPreFlightSnapshot]
    @ObservationIgnored private let isGroupCommandInFlightProvider: @MainActor () -> Bool
    @ObservationIgnored private let isExternalCommissioningProvider: @MainActor () -> Bool
    @ObservationIgnored private let isDirectSoftAPActiveOrBusyProvider: @MainActor () -> Bool
    @ObservationIgnored private let claimedHostsProvider: @MainActor (UUID?) -> Set<String>
    @ObservationIgnored private let onBeforeCommissioning: @MainActor () -> Void
    @ObservationIgnored private let onUpsertCommissionedCamera: @MainActor (KitCamera, Bool) -> Void
    @ObservationIgnored private let onSaveAsDefaultShowWiFi: @MainActor (String, String) -> Bool
    @ObservationIgnored private let initialTelemetryWaitTimeout: Duration
    @ObservationIgnored private let now: @Sendable () -> MonotonicInstant
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let dateNow: @Sendable () -> Date
    @ObservationIgnored private let logStore: SessionLogStore?

    @ObservationIgnored private var activeRunTask: Task<CurrentWiFiCommissionReport?, Never>?
    @ObservationIgnored private var activeRunTaskID: UUID?
    @ObservationIgnored private var cancelledForRecording = false
    @ObservationIgnored private var cancelledByUser = false
    @ObservationIgnored private var ownsBluetoothGate = false
    /// Cameras currently inside an in-flight `session.connect(...)` call launched by this coordinator.
    /// Cleared immediately when `session.connect(...)` returns; never exempts any camera after its
    /// first `02/80` telemetry frame arrives.
    @ObservationIgnored private var connectingSessionIDs: Set<UUID> = []

    /// Uses OpenCineCore's named `MonotonicInstant.now` and `hostSleep(for:)` defaults to avoid
    /// Swift 6.2 cross-module closure-literal async default bugs (`swiftlang/swift#92017`).
    public init(
        vault: WiFiSSIDCredentialVault,
        networkProvider: any CurrentWiFiNetworkProvider,
        transport: any DJIStationTransport,
        bluetoothGate: BluetoothSerialGate = BluetoothSerialGate(),
        localStationIPProvider: (@MainActor () -> String?)? = nil,
        savedShowSSIDProvider: @escaping @MainActor () -> String = { "" },
        kitCamerasProvider: @escaping @MainActor () -> [KitCamera] = { [] },
        discoveredCamerasProvider: @escaping @MainActor () -> [DJIDiscoveredCamera] = { [] },
        djiSessionProvider: @escaping @MainActor (UUID) -> DJIStationSession? = { _ in nil },
        phoneSessionProvider: @escaping @MainActor (UUID) -> PhoneCameraSession? = { _ in nil },
        safetySnapshotsProvider: @escaping @MainActor () -> [CurrentWiFiCameraPreFlightSnapshot] = { [] },
        isGroupCommandInFlightProvider: @escaping @MainActor () -> Bool = { false },
        isExternalCommissioningProvider: @escaping @MainActor () -> Bool = { false },
        isDirectSoftAPActiveOrBusyProvider: @escaping @MainActor () -> Bool = { false },
        claimedHostsProvider: @escaping @MainActor (UUID?) -> Set<String> = { _ in [] },
        onBeforeCommissioning: @escaping @MainActor () -> Void = {},
        onUpsertCommissionedCamera: @escaping @MainActor (KitCamera, Bool) -> Void = { _, _ in },
        onSaveAsDefaultShowWiFi: @escaping @MainActor (String, String) -> Bool = { _, _ in false },
        initialTelemetryWaitTimeout: Duration = .seconds(2),
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        sleep: @escaping @Sendable (Duration) async throws -> Void = hostSleep(for:),
        dateNow: @escaping @Sendable () -> Date = Date.init,
        logStore: SessionLogStore? = SessionLogStore.shared
    ) {
        self.vault = vault
        self.networkProvider = networkProvider
        self.transport = transport
        self.bluetoothGate = bluetoothGate
        self.localStationIPProvider = localStationIPProvider
        self.savedShowSSIDProvider = savedShowSSIDProvider
        self.kitCamerasProvider = kitCamerasProvider
        self.discoveredCamerasProvider = discoveredCamerasProvider
        self.djiSessionProvider = djiSessionProvider
        self.phoneSessionProvider = phoneSessionProvider
        self.safetySnapshotsProvider = safetySnapshotsProvider
        self.isGroupCommandInFlightProvider = isGroupCommandInFlightProvider
        self.isExternalCommissioningProvider = isExternalCommissioningProvider
        self.isDirectSoftAPActiveOrBusyProvider = isDirectSoftAPActiveOrBusyProvider
        self.claimedHostsProvider = claimedHostsProvider
        self.onBeforeCommissioning = onBeforeCommissioning
        self.onUpsertCommissionedCamera = onUpsertCommissionedCamera
        self.onSaveAsDefaultShowWiFi = onSaveAsDefaultShowWiFi
        self.initialTelemetryWaitTimeout = initialTelemetryWaitTimeout
        self.now = now
        self.sleep = sleep
        self.dateNow = dateNow
        self.logStore = logStore

        self.networkProvider.onAuthorizationChanged = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.state.isBusy else { return }
                _ = await self.refreshCurrentNetwork()
            }
        }
    }

    // MARK: - Vault Helpers

    public func hasSavedPassword(forSSID ssid: String) -> Bool {
        vault.hasSavedPassword(forSSID: ssid)
    }

    public func readSavedPassword(forSSID ssid: String) throws -> String? {
        try vault.readPassword(forSSID: ssid)
    }

    public func savePassword(_ password: String, forSSID ssid: String) throws {
        try vault.savePassword(password, forSSID: ssid)
    }

    public func deleteSavedPassword(forSSID ssid: String) throws {
        try vault.deletePassword(forSSID: ssid)
    }

    // MARK: - Network Refresh & Pre-Flight Evaluation

    @discardableResult
    public func refreshCurrentNetwork(targetSSIDOverride: String? = nil) async -> CurrentWiFiNetworkInfo {
        let wasIdle: Bool = {
            if case .idle = state { return true }
            return false
        }()
        if wasIdle {
            state = .refreshingNetwork
        }
        let info = await networkProvider.fetchCurrentNetwork()
        currentNetwork = info
        preFlightWarnings = evaluatePreFlightWarnings(
            targetSSID: targetSSIDOverride ?? info.ssid,
            networkOverride: info
        )
        if case .refreshingNetwork = state {
            state = .idle
        }
        return info
    }

    public func requestLocationPermissionForSSIDIfNeeded() {
        networkProvider.requestLocationPermissionForSSIDIfNeeded()
    }

    public func currentBlockReason(networkOverride: CurrentWiFiNetworkInfo? = nil) -> CurrentWiFiCommissionBlockReason? {
        let info = networkOverride ?? currentNetwork ?? CurrentWiFiNetworkInfo(
            ssid: nil,
            localIPv4: localStationIPProvider?()
        )
        let hasStationIP = effectiveHasLocalStationIP(for: info)
        let externalBTBusy = bluetoothGate.isBusy && !ownsBluetoothGate
        return CurrentWiFiCommissionPolicy.blockReason(
            networkInfo: info,
            hasLocalStationIP: hasStationIP,
            cameras: safetySnapshotsProvider(),
            isGroupCommandInFlight: isGroupCommandInFlightProvider(),
            isDirectSoftAPActiveOrBusy: isDirectSoftAPActiveOrBusyProvider(),
            isCommissioningInProgress: isExternalCommissioningProvider() || externalBTBusy
        )
    }

    /// True ONLY while this coordinator is actively executing `session.connect(...)` for `cameraID`.
    public func isInternallyConnectingCamera(_ cameraID: UUID) -> Bool {
        connectingSessionIDs.contains(cameraID)
    }

    public func evaluatePreFlightWarnings(
        targetSSID: String?,
        networkOverride: CurrentWiFiNetworkInfo? = nil,
        postJoinUnreachableCount: Int = 0,
        sawLocalNetworkDenied: Bool = false
    ) -> [CurrentWiFiPreFlightWarning] {
        let info = networkOverride ?? currentNetwork ?? CurrentWiFiNetworkInfo(
            ssid: nil,
            localIPv4: localStationIPProvider?()
        )
        let warnings = CurrentWiFiCommissionPolicy.warnings(
            networkInfo: info,
            targetSSID: targetSSID,
            savedShowSSID: savedShowSSIDProvider(),
            cameras: safetySnapshotsProvider(),
            discoveredCameras: discoveredCamerasProvider(),
            postJoinUnreachableCount: postJoinUnreachableCount,
            sawLocalNetworkDenied: sawLocalNetworkDenied
        )
        preFlightWarnings = warnings
        return warnings
    }

    public func clearResult() {
        guard !state.isBusy else { return }
        state = .idle
        cameraProgress = []
    }

    // MARK: - Recording-Safety & User Cancellation

    public func cancelForRecording() {
        guard let task = activeRunTask else { return }
        cancelledForRecording = true
        task.cancel()
        log("cancelled Bring-All-to-Current-Wi-Fi because recording started")
    }

    public func cancelAndDrainForRecording() async {
        guard let task = activeRunTask else { return }
        cancelForRecording()
        _ = await task.value
    }

    public func cancelActiveRun() {
        guard let task = activeRunTask else { return }
        cancelledByUser = true
        task.cancel()
        log("cancelled Bring-All-to-Current-Wi-Fi by operator")
    }

    // MARK: - Orchestration

    /// Brings all saved kit cameras (plus any explicitly selected nearby BLE cameras in
    /// `includeDiscoveredBLEIDs`) onto `rawSSID` while:
    /// 1. Reserving single-run ownership synchronously before any `await`.
    /// 2. Strictly refusing whenever ANY camera is recording, connected-unknown, in a transitional
    ///    `02/80` state, busy, Direct SoftAP is active, or no local Wi-Fi is active.
    /// 3. Verifying the controller's active Wi-Fi SSID/subnet matches `rawSSID` before saving
    ///    credentials or transmitting BLE frames.
    /// 4. Preserving the saved `SHOW` kit profile and default Keychain secret untouched unless
    ///    `saveAsDefaultShowWiFi` is explicitly `true` (default `false`).
    /// 5. Skipping BLE commissioning for cameras already reachable on the current LAN subnet,
    ///    confirming STOPPED telemetry on freshly connected cameras before subsequent BLE joins,
    ///    and serializing BLE commissioning (`07/47` + `07/48`) through `BluetoothSerialGate`.
    @discardableResult
    public func bringAllCameras(
        toSSID rawSSID: String,
        password explicitPassword: String? = nil,
        savePasswordToVault: Bool = true,
        saveAsDefaultShowWiFi: Bool = false,
        includeDiscoveredBLEIDs: Set<UUID> = []
    ) async -> CurrentWiFiCommissionReport? {
        // Reserve single-run ownership synchronously BEFORE any `await` so rapid double-taps
        // can never start overlapping runs or overwrite `activeRunTask`.
        guard !state.isBusy, activeRunTask == nil else {
            return nil
        }

        let displayTarget = WiFiSSIDCredentialVault.normalizeSSID(rawSSID) ?? rawSSID
        cancelledForRecording = false
        cancelledByUser = false
        state = .running(targetSSID: displayTarget, detail: "Checking current Wi-Fi…")

        let runTaskID = UUID()
        let task = Task<CurrentWiFiCommissionReport?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                if self.activeRunTaskID == runTaskID {
                    self.activeRunTask = nil
                    self.activeRunTaskID = nil
                }
                self.connectingSessionIDs.removeAll()
            }
            return await self.prepareAndPerformBringAll(
                rawSSID: rawSSID,
                explicitPassword: explicitPassword,
                savePasswordToVault: savePasswordToVault,
                saveAsDefaultShowWiFi: saveAsDefaultShowWiFi,
                includeDiscoveredBLEIDs: includeDiscoveredBLEIDs
            )
        }
        activeRunTaskID = runTaskID
        activeRunTask = task
        return await task.value
    }

    // MARK: - Private Execution Pipeline

    private var isRunCancelled: Bool {
        Task.isCancelled || cancelledForRecording || cancelledByUser
    }

    private func prepareAndPerformBringAll(
        rawSSID: String,
        explicitPassword: String?,
        savePasswordToVault: Bool,
        saveAsDefaultShowWiFi: Bool,
        includeDiscoveredBLEIDs: Set<UUID>
    ) async -> CurrentWiFiCommissionReport? {
        let freshNetwork = await networkProvider.fetchCurrentNetwork()
        currentNetwork = freshNetwork

        if isRunCancelled {
            state = .idle
            return nil
        }

        if let block = currentBlockReason(networkOverride: freshNetwork) {
            cameraProgress = []
            state = .refused(block)
            preFlightWarnings = evaluatePreFlightWarnings(targetSSID: rawSSID, networkOverride: freshNetwork)
            log("refused targetSSID=\(WiFiSSIDCredentialVault.normalizeSSID(rawSSID) ?? "<empty>") reason=\(block.localizedDescription)")
            return nil
        }

        guard let targetSSID = WiFiSSIDCredentialVault.normalizeSSID(rawSSID) else {
            state = .failed(CurrentWiFiVaultError.invalidSSID.localizedDescription)
            return nil
        }

        // Reject stale target SSID if iOS reports the controller is now on a different Wi-Fi network.
        if let detectedSSID = freshNetwork.ssid, detectedSSID != targetSSID {
            cameraProgress = []
            state = .failed("Controller Wi-Fi is currently \"\(detectedSSID)\", not \"\(targetSSID)\". Refresh and try again.")
            preFlightWarnings = evaluatePreFlightWarnings(targetSSID: detectedSSID, networkOverride: freshNetwork)
            log("refused ssidMismatch requested=\(targetSSID) active=\(detectedSSID)")
            return nil
        }

        // Resolve passphrase from explicit input or per-SSID Keychain vault.
        let resolvedPassword: String
        if let explicitPassword {
            resolvedPassword = explicitPassword
            if savePasswordToVault {
                do {
                    try vault.savePassword(explicitPassword, forSSID: targetSSID)
                } catch {
                    state = .failed(
                        WiFiSSIDCredentialVault.redactSecret(explicitPassword, in: error.localizedDescription)
                    )
                    return nil
                }
            }
        } else {
            do {
                guard let stored = try vault.readPassword(forSSID: targetSSID) else {
                    state = .failed("Enter the Wi-Fi password for \(targetSSID) to save it to Keychain and bring cameras onto this network.")
                    return nil
                }
                resolvedPassword = stored
            } catch {
                state = .failed(error.localizedDescription)
                return nil
            }
        }

        // Explicit opt-in ONLY: never overwrite saved SHOW profile unless requested.
        var didSaveAsDefault = false
        if saveAsDefaultShowWiFi {
            didSaveAsDefault = onSaveAsDefaultShowWiFi(targetSSID, resolvedPassword)
            guard didSaveAsDefault else {
                state = .failed("Could not update saved SHOW Wi-Fi default.")
                return nil
            }
        }

        return await performBringAll(
            targetSSID: targetSSID,
            password: resolvedPassword,
            networkInfo: freshNetwork,
            savedAsDefaultShowWiFi: didSaveAsDefault,
            includeDiscoveredBLEIDs: includeDiscoveredBLEIDs
        )
    }

    private func performBringAll(
        targetSSID: String,
        password: String,
        networkInfo: CurrentWiFiNetworkInfo,
        savedAsDefaultShowWiFi: Bool,
        includeDiscoveredBLEIDs: Set<UUID>
    ) async -> CurrentWiFiCommissionReport? {
        onBeforeCommissioning()
        state = .running(targetSSID: targetSSID, detail: "Checking cameras on \(targetSSID)…")
        log("starting targetSSID=\(targetSSID) localIP=\(networkInfo.localIPv4 ?? "none") saveAsDefault=\(savedAsDefaultShowWiFi)")

        // Build deduplicated target list: saved kit cameras first, plus ONLY explicitly selected
        // unsaved nearby BLE cameras so stale scans from other sheets never receive credentials.
        let savedCameras = kitCamerasProvider()
        let savedBLEIDs = Set(savedCameras.compactMap(\.bleIdentifier))
        let selectedExtras = discoveredCamerasProvider().filter {
            !savedBLEIDs.contains($0.id) && includeDiscoveredBLEIDs.contains($0.id)
        }

        var targets: [TargetKind] = savedCameras.map { .savedKit($0) }
        targets.append(contentsOf: selectedExtras.map { .discoveredBLE($0) })

        cameraProgress = targets.map {
            CurrentWiFiCameraProgress(
                id: $0.id,
                nickname: $0.nickname,
                modelName: $0.modelName,
                phase: .pending
            )
        }

        var outcomesByID: [UUID: CurrentWiFiCameraOutcome] = [:]
        var lanProbeTargets: [(KitCamera, DJIStationSession)] = []
        var bleQueue: [(target: TargetKind, discovered: DJIDiscoveredCamera, savedCamera: KitCamera?)] = []
        var freshlyConnectedSessions: [DJIStationSession] = []
        var sawLocalNetworkDenied = false
        var postJoinUnreachableCount = 0

        // Step 1: Classify already-warm current-LAN cameras, unsupported families, and LAN probe candidates.
        for target in targets {
            switch target {
            case .savedKit(let cam):
                switch cam.family {
                case .djiStation:
                    guard let session = djiSessionProvider(cam.id) else {
                        if let bleID = cam.bleIdentifier {
                            let discovered = DJIDiscoveredCamera(
                                id: bleID,
                                name: cam.bleAdvertisedName ?? cam.modelName,
                                modelName: cam.modelName,
                                modelId: cam.modelId
                            )
                            bleQueue.append((target: .savedKit(cam), discovered: discovered, savedCamera: cam))
                        } else {
                            setOutcome(.skippedUnsupported("No active DJI session or saved Bluetooth ID available."), for: cam.id, outcomes: &outcomesByID)
                        }
                        continue
                    }
                    if session.telemetry.recording.isConfirmedRecording {
                        setOutcome(.skippedRecording, for: cam.id, outcomes: &outcomesByID)
                        continue
                    }
                    if case .connected(let host) = session.linkStatus,
                       networkInfo.containsHostOnCurrentSubnet(host)
                    {
                        setOutcome(.alreadyOnCurrentLAN(host: host), for: cam.id, outcomes: &outcomesByID)
                        continue
                    }
                    setPhase(.checkingLAN, for: cam.id)
                    lanProbeTargets.append((cam, session))

                case .iPhoneCamera:
                    if let phone = phoneSessionProvider(cam.id) {
                        if phone.telemetry.recording.isConfirmedRecording {
                            setOutcome(.skippedRecording, for: cam.id, outcomes: &outcomesByID)
                        } else if case .connected(let host) = phone.linkStatus,
                                  networkInfo.containsHostOnCurrentSubnet(host)
                        {
                            setOutcome(.alreadyOnCurrentLAN(host: host), for: cam.id, outcomes: &outcomesByID)
                        } else {
                            setOutcome(
                                .skippedUnsupported("iPhone Camera Nodes join Wi-Fi in iOS Settings (BLE station commissioning is DJI-only)."),
                                for: cam.id,
                                outcomes: &outcomesByID
                            )
                        }
                    } else {
                        setOutcome(
                            .skippedUnsupported("iPhone Camera Nodes join Wi-Fi in iOS Settings."),
                            for: cam.id,
                            outcomes: &outcomesByID
                        )
                    }

                case .insta360GPSRemote, .insta360Luna, .djiBluetooth, .insta360Bluetooth, .zoomBTA1:
                    setOutcome(
                        .skippedUnsupported("DJI station BLE Wi-Fi commissioning does not apply to \(cam.modelName)."),
                        for: cam.id,
                        outcomes: &outcomesByID
                    )
                }

            case .discoveredBLE(let discovered):
                bleQueue.append((target: target, discovered: discovered, savedCamera: nil))
            }
        }

        // Step 2: Structured parallel Warm-LAN Fast-Path (`allowBLEFallback: false`) with immediate
        // cancellation propagation into each session's pending connect task.
        if !lanProbeTargets.isEmpty && !isRunCancelled {
            state = .running(targetSSID: targetSSID, detail: "Checking \(lanProbeTargets.count) camera\(lanProbeTargets.count == 1 ? "" : "s") already on \(targetSSID)…")
            await withTaskGroup(of: Void.self) { group in
                for (cam, session) in lanProbeTargets {
                    group.addTask {
                        await self.probeCameraOnCurrentLAN(
                            cam: cam,
                            session: session,
                            networkInfo: networkInfo
                        )
                    }
                }
                await group.waitForAll()
            }

            let discoveredByID = Dictionary(uniqueKeysWithValues: discoveredCamerasProvider().map { ($0.id, $0) })

            for (cam, session) in lanProbeTargets {
                if isRunCancelled {
                    setOutcome(cancellationOutcome(), for: cam.id, outcomes: &outcomesByID)
                    continue
                }
                if session.telemetry.recording.isConfirmedRecording {
                    setOutcome(.skippedRecording, for: cam.id, outcomes: &outcomesByID)
                    continue
                }
                if case .connected(let host) = session.linkStatus,
                   networkInfo.containsHostOnCurrentSubnet(host)
                {
                    freshlyConnectedSessions.append(session)
                    setOutcome(.alreadyOnCurrentLAN(host: host), for: cam.id, outcomes: &outcomesByID)
                    continue
                }
                // Skip BLE fallback for ALL permanent LAN failures (Local Network denied,
                // unsupported subnet, or no local Wi-Fi), not just Local Network denial.
                if let stationError = session.lastStationError, stationError.isPermanentLANFailure {
                    if stationError == .localNetworkDenied {
                        sawLocalNetworkDenied = true
                    }
                    setOutcome(.failed(stationError.localizedDescription), for: cam.id, outcomes: &outcomesByID)
                    continue
                }
                if let bleID = cam.bleIdentifier {
                    let discovered = discoveredByID[bleID] ?? DJIDiscoveredCamera(
                        id: bleID,
                        name: cam.bleAdvertisedName ?? cam.modelName,
                        modelName: cam.modelName,
                        modelId: cam.modelId
                    )
                    bleQueue.append((target: .savedKit(cam), discovered: discovered, savedCamera: cam))
                } else {
                    setOutcome(
                        .skippedUnsupported("No saved Bluetooth ID — scan nearby cameras to commission over BLE."),
                        for: cam.id,
                        outcomes: &outcomesByID
                    )
                }
            }
        } else if !lanProbeTargets.isEmpty {
            for (cam, _) in lanProbeTargets {
                setOutcome(cancellationOutcome(), for: cam.id, outcomes: &outcomesByID)
            }
        }

        // Before starting BLE commissioning for remaining cameras, wait briefly for any freshly
        // connected Step 2 sessions to report confirmed STOPPED telemetry. If any reports
        // recording, transitional STARTING/STOPPING (.unknown), or times out still .unknown,
        // `currentBlockReason` will refuse all subsequent BLE work.
        if !bleQueue.isEmpty && !freshlyConnectedSessions.isEmpty && !isRunCancelled {
            await waitForConfirmedStopped(sessions: freshlyConnectedSessions)
        }

        // Step 3: Serialized BLE commissioning (`07/47` + `07/48`) for remaining DJI cameras.
        var abortBlockReason: CurrentWiFiCommissionBlockReason?
        var abortNetworkError: String?
        let expectedSubnetPrefix = networkInfo.localIPv4.flatMap(ShowSubnetAudit.ipv4Slash24Prefix)

        for item in bleQueue {
            let targetID = item.target.id
            if isRunCancelled {
                setOutcome(cancellationOutcome(), for: targetID, outcomes: &outcomesByID)
                continue
            }
            if sawLocalNetworkDenied {
                setOutcome(.failed(DJIStationError.localNetworkDenied.localizedDescription), for: targetID, outcomes: &outcomesByID)
                continue
            }
            if let abortNetworkError {
                setOutcome(.failed(abortNetworkError), for: targetID, outcomes: &outcomesByID)
                continue
            }
            if let abortBlockReason {
                setOutcome(outcomeForBlock(abortBlockReason), for: targetID, outcomes: &outcomesByID)
                continue
            }

            // Re-verify live Wi-Fi network & safety state before acquiring BLE.
            let preBLEVerification = await verifyLiveNetworkAndSafety(
                targetSSID: targetSSID,
                expectedSubnetPrefix: expectedSubnetPrefix
            )
            switch preBLEVerification {
            case .ok:
                break
            case .blocked(let reason):
                abortBlockReason = reason
                setOutcome(outcomeForBlock(reason), for: targetID, outcomes: &outcomesByID)
                continue
            case .networkChanged(let message):
                abortNetworkError = message
                setOutcome(.failed(message), for: targetID, outcomes: &outcomesByID)
                continue
            }

            setPhase(.commissioningBLE(detail: "Pairing with \(item.target.nickname) over Bluetooth…"), for: targetID)
            state = .running(targetSSID: targetSSID, detail: "Bringing \(item.target.nickname) onto \(targetSSID)…")

            do {
                let result = try await bluetoothGate.withExclusiveAccess(
                    onWaiting: { [weak self] in
                        self?.setPhase(.waitingForBluetooth, for: targetID)
                    },
                    operation: { [weak self] in
                        guard let self else { throw CancellationError() }
                        self.ownsBluetoothGate = true
                        defer { self.ownsBluetoothGate = false }

                        try Task.checkCancellation()
                        if self.isRunCancelled {
                            throw CancellationError()
                        }
                        let gatedCheck = await self.verifyLiveNetworkAndSafety(
                            targetSSID: targetSSID,
                            expectedSubnetPrefix: expectedSubnetPrefix
                        )
                        switch gatedCheck {
                        case .ok:
                            break
                        case .blocked(let reason):
                            throw AbortError.blocked(reason)
                        case .networkChanged(let message):
                            throw AbortError.networkChanged(message)
                        }

                        let excluded = self.claimedHostsProvider(item.savedCamera?.id)
                        return try await self.transport.commissionToStation(
                            camera: item.discovered,
                            ssid: targetSSID,
                            password: password,
                            excludingHosts: excluded,
                            progress: { [weak self] step in
                                let safeStep = WiFiSSIDCredentialVault.redactSecret(password, in: step)
                                self?.setPhase(.commissioningBLE(detail: safeStep), for: targetID)
                                self?.state = .running(targetSSID: targetSSID, detail: "\(item.target.nickname): \(safeStep)")
                            }
                        )
                    }
                )

                // Check cancellation BEFORE mutating kit state or opening post-join LAN links.
                if isRunCancelled {
                    setOutcome(cancellationOutcome(), for: targetID, outcomes: &outcomesByID)
                    continue
                }

                // Upsert / update camera identity & lastKnownHost without ever touching SHOW SSID/secret.
                let updatedCamera = buildUpdatedCamera(
                    existing: item.savedCamera,
                    discovered: item.discovered,
                    result: result
                )
                onUpsertCommissionedCamera(updatedCamera, item.savedCamera == nil)

                if let postJoinError = result.postJoinLANError {
                    if postJoinError == .localNetworkDenied {
                        sawLocalNetworkDenied = true
                    }
                    let safeMessage = WiFiSSIDCredentialVault.redactSecret(password, in: postJoinError.localizedDescription)
                    setOutcome(.failed(safeMessage), for: targetID, outcomes: &outcomesByID)
                    continue
                }

                if let verifiedHost = result.verifiedHost {
                    var connectedSession: DJIStationSession?
                    if let session = djiSessionProvider(updatedCamera.id), !isRunCancelled {
                        connectingSessionIDs.insert(updatedCamera.id)
                        defer { connectingSessionIDs.remove(updatedCamera.id) }
                        await withTaskCancellationHandler {
                            await session.connect(explicitHost: verifiedHost, allowBLEFallback: false)
                        } onCancel: {
                            Task { @MainActor in
                                session.cancelPendingConnect()
                            }
                        }
                        if session.lastStationError == .localNetworkDenied {
                            sawLocalNetworkDenied = true
                            setOutcome(.failed(DJIStationError.localNetworkDenied.localizedDescription), for: targetID, outcomes: &outcomesByID)
                            continue
                        }
                        if session.linkStatus.isConnected {
                            connectedSession = session
                        }
                    }
                    if isRunCancelled {
                        setOutcome(cancellationOutcome(), for: targetID, outcomes: &outcomesByID)
                        continue
                    }
                    setOutcome(.commissioned(host: verifiedHost), for: targetID, outcomes: &outcomesByID)
                    // Wait for this newly commissioned camera to confirm STOPPED telemetry before
                    // moving on to another BLE camera in the batch.
                    if let connectedSession, bleQueue.last?.target.id != targetID {
                        await waitForConfirmedStopped(sessions: [connectedSession])
                    }
                } else {
                    var connectedHost: String?
                    var connectedSession: DJIStationSession?
                    if let session = djiSessionProvider(updatedCamera.id), !isRunCancelled {
                        connectingSessionIDs.insert(updatedCamera.id)
                        defer { connectingSessionIDs.remove(updatedCamera.id) }
                        await withTaskCancellationHandler {
                            await session.connect(explicitHost: "", allowBLEFallback: false)
                        } onCancel: {
                            Task { @MainActor in
                                session.cancelPendingConnect()
                            }
                        }
                        if case .connected(let host) = session.linkStatus,
                           networkInfo.containsHostOnCurrentSubnet(host)
                        {
                            connectedHost = host
                            connectedSession = session
                        } else if session.lastStationError == .localNetworkDenied {
                            sawLocalNetworkDenied = true
                        }
                    }
                    if isRunCancelled {
                        setOutcome(cancellationOutcome(), for: targetID, outcomes: &outcomesByID)
                        continue
                    }
                    if let connectedHost {
                        setOutcome(.commissioned(host: connectedHost), for: targetID, outcomes: &outcomesByID)
                        if let connectedSession, bleQueue.last?.target.id != targetID {
                            await waitForConfirmedStopped(sessions: [connectedSession])
                        }
                    } else if sawLocalNetworkDenied {
                        setOutcome(.failed(DJIStationError.localNetworkDenied.localizedDescription), for: targetID, outcomes: &outcomesByID)
                    } else {
                        postJoinUnreachableCount += 1
                        let subnetHint = networkInfo.localIPv4.flatMap(ShowSubnetAudit.ipv4Slash24Prefix).map { "\($0).x" } ?? "the local subnet"
                        setOutcome(
                            .failed("Joined \(targetSSID) over Bluetooth, but camera did not answer on \(subnetHint) — check for AP Client Isolation (Guest Wi-Fi)."),
                            for: targetID,
                            outcomes: &outcomesByID
                        )
                    }
                }
            } catch is CancellationError {
                setOutcome(cancellationOutcome(), for: targetID, outcomes: &outcomesByID)
            } catch AbortError.blocked(let reason) {
                abortBlockReason = reason
                setOutcome(outcomeForBlock(reason), for: targetID, outcomes: &outcomesByID)
            } catch AbortError.networkChanged(let message) {
                abortNetworkError = message
                setOutcome(.failed(message), for: targetID, outcomes: &outcomesByID)
            } catch {
                let safeMessage = WiFiSSIDCredentialVault.redactSecret(password, in: error.localizedDescription)
                setOutcome(.failed(safeMessage), for: targetID, outcomes: &outcomesByID)
            }
        }

        let orderedResults: [CurrentWiFiCameraResult] = targets.map { target in
            let outcome = outcomesByID[target.id] ?? (isRunCancelled ? cancellationOutcome() : .failed("Commissioning did not complete."))
            return CurrentWiFiCameraResult(
                id: target.id,
                nickname: target.nickname,
                modelName: target.modelName,
                outcome: outcome
            )
        }

        let latestNetwork = currentNetwork ?? networkInfo
        let finalWarnings = evaluatePreFlightWarnings(
            targetSSID: targetSSID,
            networkOverride: latestNetwork,
            postJoinUnreachableCount: postJoinUnreachableCount,
            sawLocalNetworkDenied: sawLocalNetworkDenied
        )
        let wasUserCancel = cancelledByUser || (Task.isCancelled && !cancelledForRecording)
        let report = CurrentWiFiCommissionReport(
            targetSSID: targetSSID,
            localIPv4: latestNetwork.localIPv4,
            savedAsDefaultShowWiFi: savedAsDefaultShowWiFi,
            wasCancelledByUser: wasUserCancel,
            wasCancelledForRecording: cancelledForRecording,
            results: orderedResults,
            warnings: finalWarnings,
            completedAt: dateNow()
        )
        lastReport = report
        if cancelledForRecording || wasUserCancel {
            state = .cancelled(report)
        } else if let abortBlockReason, orderedResults.allSatisfy({ !$0.outcome.isSuccess }) {
            state = .refused(abortBlockReason)
        } else {
            state = .completed(report)
        }
        // Zero credential logging: log SSID and counts only — never the password.
        log("finished targetSSID=\(targetSSID) joined=\(report.commissionedCount) alreadyLAN=\(report.alreadyOnLANCount) cancelled=\(report.cancelledCount) skipped=\(report.skippedCount) failed=\(report.failedCount) isolated=\(postJoinUnreachableCount)")
        return report
    }

    private func probeCameraOnCurrentLAN(
        cam: KitCamera,
        session: DJIStationSession,
        networkInfo: CurrentWiFiNetworkInfo
    ) async {
        guard !isRunCancelled else { return }
        if case .connected(let oldHost) = session.linkStatus,
           !networkInfo.containsHostOnCurrentSubnet(oldHost)
        {
            guard session.telemetry.recording.isConfirmedStopped, !isRunCancelled else { return }
            session.disconnect()
        }
        guard !isRunCancelled else { return }
        let preferredHost: String
        if let last = cam.lastKnownHost, networkInfo.containsHostOnCurrentSubnet(last) {
            preferredHost = last
        } else {
            preferredHost = ""
        }
        connectingSessionIDs.insert(cam.id)
        defer { connectingSessionIDs.remove(cam.id) }
        await withTaskCancellationHandler {
            await session.connect(explicitHost: preferredHost, allowBLEFallback: false)
        } onCancel: {
            Task { @MainActor in
                session.cancelPendingConnect()
            }
        }
    }

    private enum LiveVerification {
        case ok
        case blocked(CurrentWiFiCommissionBlockReason)
        case networkChanged(String)
    }

    private func verifyLiveNetworkAndSafety(
        targetSSID: String,
        expectedSubnetPrefix: String?
    ) async -> LiveVerification {
        let liveNetwork = await networkProvider.fetchCurrentNetwork()
        currentNetwork = liveNetwork
        if let reason = currentBlockReason(networkOverride: liveNetwork) {
            return .blocked(reason)
        }
        if let detected = liveNetwork.ssid, detected != targetSSID {
            return .networkChanged("Controller Wi-Fi switched to \"\(detected)\" mid-run; stopped commissioning onto \"\(targetSSID)\".")
        }
        if let expectedSubnetPrefix,
           let livePrefix = liveNetwork.localIPv4.flatMap(ShowSubnetAudit.ipv4Slash24Prefix),
           livePrefix != expectedSubnetPrefix
        {
            return .networkChanged("Controller Wi-Fi subnet changed from \(expectedSubnetPrefix).x to \(livePrefix).x mid-run; stopped commissioning.")
        }
        return .ok
    }

    /// Waits up to `initialTelemetryWaitTimeout` for freshly connected DJI sessions to deliver an
    /// initial `0x02/0x80` STOPPED frame before allowing subsequent BLE commissioning. Stops early
    /// immediately if any session reports confirmed recording, transitional STARTING/STOPPING, or cancels.
    private func waitForConfirmedStopped(sessions: [DJIStationSession]) async {
        guard initialTelemetryWaitTimeout > .zero else { return }
        let deadline = now() + initialTelemetryWaitTimeout
        while !isRunCancelled && now() < deadline {
            var allResolved = true
            for session in sessions {
                guard session.linkStatus.isConnected else { continue }
                if session.telemetry.recording.isConfirmedRecording {
                    return
                }
                if session.status0280ObservationCount > 0 && !session.telemetry.recording.isConfirmedStopped {
                    // Camera emitted a transitional STARTING/STOPPING or non-stopped 02/80 frame;
                    // stop waiting immediately so currentBlockReason refuses subsequent BLE work.
                    return
                }
                if !session.telemetry.recording.isConfirmedStopped {
                    allResolved = false
                }
            }
            if allResolved {
                return
            }
            do {
                try await sleep(.milliseconds(20))
            } catch {
                return
            }
        }
    }

    private func cancellationOutcome() -> CurrentWiFiCameraOutcome {
        cancelledForRecording ? .skippedRecording : .cancelled
    }

    private func outcomeForBlock(_ reason: CurrentWiFiCommissionBlockReason) -> CurrentWiFiCameraOutcome {
        if case .recordingInProgress = reason {
            return .skippedRecording
        }
        return .failed(reason.localizedDescription)
    }

    private func buildUpdatedCamera(
        existing: KitCamera?,
        discovered: DJIDiscoveredCamera,
        result: DJICommissionResult
    ) -> KitCamera {
        if var existing {
            existing.modelName = discovered.modelName
            existing.modelId = discovered.modelId ?? existing.modelId
            existing.bleAdvertisedName = discovered.name
            if !result.stationIdentity.isEmpty {
                existing.stationIdentity = result.stationIdentity
            }
            if let verifiedHost = result.verifiedHost {
                existing.lastKnownHost = verifiedHost
            }
            existing.capabilities[.discover] = .confirmed
            existing.capabilities[.pair] = .confirmed
            if result.verifiedHost != nil {
                existing.capabilities[.joinShowNetwork] = .confirmed
            }
            return existing
        }
        return KitCamera(
            nickname: discovered.modelName,
            role: "",
            family: .djiStation,
            modelName: discovered.modelName,
            modelId: discovered.modelId,
            bleIdentifier: discovered.id,
            bleAdvertisedName: discovered.name,
            stationIdentity: result.stationIdentity.isEmpty ? nil : result.stationIdentity,
            lastKnownHost: result.verifiedHost,
            capabilities: [
                .discover: .confirmed,
                .pair: .confirmed,
                .joinShowNetwork: result.verifiedHost != nil ? .confirmed : .unknown,
            ]
        )
    }

    private func effectiveHasLocalStationIP(for info: CurrentWiFiNetworkInfo) -> Bool {
        guard let localStationIPProvider else {
            return info.hasActiveLocalWiFi
        }
        guard let stationIP = localStationIPProvider() else {
            return false
        }
        return ShowSubnetAudit.ipv4Slash24Prefix(stationIP) != nil
    }

    private func setPhase(_ phase: CurrentWiFiCameraPhase, for id: UUID) {
        guard let idx = cameraProgress.firstIndex(where: { $0.id == id }) else { return }
        cameraProgress[idx].phase = phase
    }

    private func setOutcome(
        _ outcome: CurrentWiFiCameraOutcome,
        for id: UUID,
        outcomes: inout [UUID: CurrentWiFiCameraOutcome]
    ) {
        outcomes[id] = outcome
        setPhase(.finished(outcome), for: id)
    }

    private func log(_ message: String) {
        logStore?.append("current-wifi", message)
    }
}
