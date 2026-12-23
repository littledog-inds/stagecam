import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class CurrentWiFiTestDatalink: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        return 1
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
private final class MockCurrentWiFiNetworkProvider: CurrentWiFiNetworkProvider {
    var onAuthorizationChanged: (@MainActor () -> Void)?
    var info: CurrentWiFiNetworkInfo
    var fetchDelay: Duration = .zero
    private(set) var fetchCount = 0
    private(set) var permissionRequestCount = 0

    init(info: CurrentWiFiNetworkInfo) {
        self.info = info
    }

    func fetchCurrentNetwork() async -> CurrentWiFiNetworkInfo {
        fetchCount += 1
        if fetchDelay > .zero {
            try? await hostSleep(for: fetchDelay)
        }
        return info
    }

    func requestLocationPermissionForSSIDIfNeeded() {
        permissionRequestCount += 1
    }
}

@MainActor
private final class CurrentWiFiMockStationTransport: DJIStationTransport {
    struct CommissionCall: Equatable {
        let cameraID: UUID
        let ssid: String
        let password: String
    }

    var localIP: String? = "192.168.1.50"
    var reachableHosts: Set<String> = []
    var discoveredHosts: [String] = []
    var discoverError: Error?
    var hostIdentityMap: [String: Data] = [:]
    var commissionResultsByBLEID: [UUID: Result<DJICommissionResult, Error>] = [:]
    var commissionDelay: Duration = .zero
    var autoSendStoppedOnConnect = false
    var onCommissionStarted: (@MainActor (UUID) -> Void)?
    var onCommissionCompleted: (@MainActor (UUID) -> Void)?

    private(set) var commissionCalls: [CommissionCall] = []
    private(set) var maxConcurrentCommissions = 0
    private var activeCommissions = 0
    private(set) var frameHandlersByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { localIP }

    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] {
        if let discoverError { throw discoverError }
        guard localIP != nil else { throw DJIStationError.noLocalStationNetwork }
        return discoveredHosts.filter { !excluding.contains($0) }
    }

    func probeHost(_ host: String) async -> Bool {
        reachableHosts.contains(host)
    }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        guard localIP != nil else { throw DJIStationError.noLocalStationNetwork }
        guard reachableHosts.contains(host) else {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
        if let expectedIdentity, !expectedIdentity.isEmpty,
           let actual = hostIdentityMap[host], actual != expectedIdentity
        {
            throw DJIStationError.identityMismatch(host)
        }
        frameHandlersByHost[host] = onFrame
        if autoSendStoppedOnConnect {
            Task { @MainActor in
                onFrame(makeStatus0280Frame(stateByte0: 0x01))
            }
        }
        return CurrentWiFiTestDatalink(host: host)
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
        activeCommissions += 1
        maxConcurrentCommissions = max(maxConcurrentCommissions, activeCommissions)
        defer { activeCommissions -= 1 }

        commissionCalls.append(CommissionCall(cameraID: camera.id, ssid: ssid, password: password))
        onCommissionStarted?(camera.id)
        progress("Joining \(ssid) over Bluetooth…")
        if commissionDelay > .zero {
            try await hostSleep(for: commissionDelay)
        }
        defer { onCommissionCompleted?(camera.id) }
        if let outcome = commissionResultsByBLEID[camera.id] {
            switch outcome {
            case .success(let result):
                if let host = result.verifiedHost {
                    reachableHosts.insert(host)
                    if !result.stationIdentity.isEmpty {
                        hostIdentityMap[host] = result.stationIdentity
                    }
                }
                return result
            case .failure(let error):
                throw error
            }
        }
        return DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        true
    }
}

@MainActor
private final class CurrentWiFiMockDirectSoftAPTransport: DirectSoftAPTransport {
    var localIPv4s: [String] = ["192.168.2.2"]
    var gatewayReachable = true

    func readSoftAPCredentialsOverBLE(
        camera: DJIDiscoveredCamera,
        isEntryAllowed: @escaping @MainActor () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials {
        DirectSoftAPCredentials(ssid: "Osmo-SoftAP", passphrase: "DirectPass", wpa3: false)
    }

    func joinTemporaryHotspot(
        ssid: String,
        passphrase: String,
        wpa3: Bool,
        isAllowedToContinue: @escaping @MainActor @Sendable () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPHotspotJoinOutcome {
        DirectSoftAPHotspotJoinOutcome(localIPv4: "192.168.2.2", appliedTemporaryConfiguration: true)
    }

    func removeTemporaryHotspot(ssid: String) async {}
    func currentLocalIPv4Addresses() -> [String] { localIPv4s }
    func currentWiFiSSID() async -> String? { "Osmo-SoftAP" }
    func probeDirectGateway(_ host: String, vendor: DirectSoftAPVendor) async -> Bool { gatewayReachable }

    func openDirectDJIDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        CurrentWiFiTestDatalink(host: host)
    }
}

private struct LeakingTransportError: Error, LocalizedError {
    let raw: String
    var errorDescription: String? { raw }
}

/// Builds a 58-byte `0x02/0x80` status frame with exact 2-bit recording state byte 0:
/// `0x01` = idle/stopped, `0x41` = starting, `0x81` = recording, `0xC1` = stopping.
private func makeStatus0280Frame(stateByte0: UInt8) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = stateByte0
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera,
        receiver: Duml.senderApp,
        seq: 10,
        flags: 0x00,
        cmdSet: 0x02,
        cmdId: 0x80,
        payload: payload
    )
}

private func makeRecordingStatusFrame(recording: Bool) -> Duml.Frame {
    makeStatus0280Frame(stateByte0: recording ? 0x81 : 0x01)
}

private func makeFastTiming() -> DJIStationSession.TimingPolicy {
    DJIStationSession.TimingPolicy(
        readbackTimeout: .milliseconds(200),
        wireTimeout: .milliseconds(200),
        retransmitDelay: .milliseconds(50),
        keepaliveInterval: .zero,
        staleLinkTimeout: .seconds(30),
        reconnectDelays: [],
        capabilityTestHold: .milliseconds(10)
    )
}

// MARK: - Test Suite

@Suite("Current Wi-Fi Commissioning & Per-SSID Vault")
struct CurrentWiFiCommissioningTests {

    @Test("Per-SSID Keychain vault CRUD, arbitrary SSIDs, exact space preservation, invalid SSID rejection, and SHOW isolation")
    @MainActor
    func vaultCRUDAndIsolation() throws {
        let showAccount = StageControllerStore.showPasswordAccount
        let secrets = InMemorySecretStore(initial: [
            showAccount: "ShowRouterSecret!2026"
        ])
        let vault = WiFiSSIDCredentialVault(secrets: secrets)

        // Reject empty, whitespace-only, and control-character SSIDs.
        #expect(WiFiSSIDCredentialVault.accountKey(forSSID: "") == nil)
        #expect(WiFiSSIDCredentialVault.accountKey(forSSID: "   \t ") == nil)
        #expect(WiFiSSIDCredentialVault.accountKey(forSSID: "Bad\nSSID") == nil)
        #expect(WiFiSSIDCredentialVault.accountKey(forSSID: "Null\0SSID") == nil)
        #expect(throws: CurrentWiFiVaultError.invalidSSID) {
            try vault.savePassword("pass", forSSID: "   ")
        }
        #expect(throws: CurrentWiFiVaultError.invalidSSID) {
            _ = try vault.readPassword(forSSID: "")
        }

        // Exact SSID bytes are preserved so "Studio" and " Studio " NEVER collide in Keychain.
        let specialSSIDs = [
            "Home Wi-Fi 5GHz",
            "Studio",
            " Studio ",
            "Café:Studio/Stage #2",
            "Venue_AP (Main) 🎥",
            "SHOW",
        ]
        var seenKeys: Set<String> = []
        for ssid in specialSSIDs {
            let key = try #require(WiFiSSIDCredentialVault.accountKey(forSSID: ssid))
            #expect(key.hasPrefix(WiFiSSIDCredentialVault.accountPrefix))
            #expect(key != showAccount)
            #expect(!key.contains(ssid))
            let inserted = seenKeys.insert(key).inserted
            #expect(inserted)
        }

        // Save, read, update, and delete per-SSID passwords.
        #expect(!vault.hasSavedPassword(forSSID: "Home Wi-Fi 5GHz"))
        try vault.savePassword("FirstHomePass!", forSSID: "Home Wi-Fi 5GHz")
        #expect(vault.hasSavedPassword(forSSID: "Home Wi-Fi 5GHz"))
        #expect(try vault.readPassword(forSSID: "Home Wi-Fi 5GHz") == "FirstHomePass!")

        // Updating overwrites only that exact SSID; distinct spaced SSID remains independent.
        try vault.savePassword("UpdatedHomePass!", forSSID: "Home Wi-Fi 5GHz")
        try vault.savePassword("SpacedPass!", forSSID: " Studio ")
        try vault.savePassword("PlainPass!", forSSID: "Studio")
        #expect(try vault.readPassword(forSSID: "Home Wi-Fi 5GHz") == "UpdatedHomePass!")
        #expect(try vault.readPassword(forSSID: " Studio ") == "SpacedPass!")
        #expect(try vault.readPassword(forSSID: "Studio") == "PlainPass!")

        // Saving even an SSID literally named "SHOW" stays strictly isolated from default SHOW account.
        try vault.savePassword("VaultOnlyShowPass", forSSID: "SHOW")
        #expect(try vault.readPassword(forSSID: "SHOW") == "VaultOnlyShowPass")
        #expect(try secrets.readSecret(account: showAccount) == "ShowRouterSecret!2026")

        // Deleting removes only that SSID entry and leaves default SHOW intact.
        try vault.deletePassword(forSSID: "Home Wi-Fi 5GHz")
        #expect(!vault.hasSavedPassword(forSSID: "Home Wi-Fi 5GHz"))
        #expect(try vault.readPassword(forSSID: "Home Wi-Fi 5GHz") == nil)
        #expect(try secrets.readSecret(account: showAccount) == "ShowRouterSecret!2026")
    }

    @Test("Default saveAsDefaultShowWiFi=false preserves saved SHOW profile; explicit true updates it")
    @MainActor
    func savedShowProfileIsolationAndExplicitOptIn() async throws {
        let bleID = UUID()
        let cam = KitCamera(
            nickname: "Pocket 4 Pro",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: DJIPocket4ProWake.pocket4ProModelID,
            bleIdentifier: bleID,
            bleAdvertisedName: "OsmoPocket4P-A1B2",
            lastKnownHost: "192.168.8.201"
        )
        let kitStore = InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))
        let secrets = InMemorySecretStore(initial: [
            StageControllerStore.showPasswordAccount: "KeepMyShowSecret"
        ])
        let transport = CurrentWiFiMockStationTransport()
        transport.localIP = "192.168.1.50"
        transport.autoSendStoppedOnConnect = true
        transport.commissionResultsByBLEID[bleID] = .success(
            DJICommissionResult(verifiedHost: "192.168.1.120", stationIdentity: Data([0x00, 0x04, 0x50, 0x34, 0x50, 0x31]))
        )
        let wifiProvider = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "HomeWiFi-5G",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: kitStore,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            currentWiFiProvider: wifiProvider,
            timing: makeFastTiming()
        )

        // First use on HomeWiFi-5G with default saveAsDefaultShowWiFi = false.
        let report1 = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi-5G",
            password: "HomeWiFiPassword123",
            savePasswordToVault: true,
            saveAsDefaultShowWiFi: false
        )
        let unwrapped1 = try #require(report1)
        #expect(!unwrapped1.savedAsDefaultShowWiFi)
        #expect(unwrapped1.commissionedCount == 1)
        #expect(store.kit.showNetworkSSID == "SHOW")
        #expect(try store.loadShowNetworkPassword() == "KeepMyShowSecret")
        #expect(store.currentWiFiCommissioning.hasSavedPassword(forSSID: "HomeWiFi-5G"))
        #expect(try store.currentWiFiCommissioning.readSavedPassword(forSSID: "HomeWiFi-5G") == "HomeWiFiPassword123")

        // Second run with password: nil uses the per-SSID vault automatically.
        store.disconnectCamera(cam.id)
        transport.reachableHosts.removeAll()
        let report2 = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi-5G",
            password: nil,
            saveAsDefaultShowWiFi: false
        )
        #expect(report2?.commissionedCount == 1)
        #expect(transport.commissionCalls.last?.password == "HomeWiFiPassword123")
        #expect(store.kit.showNetworkSSID == "SHOW")
        #expect(try store.loadShowNetworkPassword() == "KeepMyShowSecret")

        // Explicit opt-in saveAsDefaultShowWiFi: true updates saved SHOW default.
        store.disconnectCamera(cam.id)
        transport.reachableHosts.removeAll()
        wifiProvider.info = CurrentWiFiNetworkInfo(
            ssid: "VenueRouter-5G",
            localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
            locationAuthorization: .authorizedWhenInUse
        )
        let report3 = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "VenueRouter-5G",
            password: "VenuePassword456",
            savePasswordToVault: true,
            saveAsDefaultShowWiFi: true
        )
        #expect(report3?.savedAsDefaultShowWiFi == true)
        #expect(store.kit.showNetworkSSID == "VenueRouter-5G")
        #expect(try store.loadShowNetworkPassword() == "VenuePassword456")
        #expect(try store.currentWiFiCommissioning.readSavedPassword(forSSID: "VenueRouter-5G") == "VenuePassword456")
    }

    @Test("Hard refusals block commissioning while recording, connected-unknown, Direct SoftAP active, Ethernet-only, or no local Wi-Fi")
    @MainActor
    func hardRefusalsBlockCommissioning() async throws {
        let bleID = UUID()
        let cam = KitCamera(
            nickname: "Action 6",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            bleIdentifier: bleID,
            lastKnownHost: "192.168.1.90"
        )
        let kitStore = InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))
        let secrets = InMemorySecretStore(initial: [
            StageControllerStore.showPasswordAccount: "ShowPass"
        ])
        let transport = CurrentWiFiMockStationTransport()
        transport.localIP = "192.168.1.50"
        transport.reachableHosts = ["192.168.1.90"]
        let wifiProvider = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "HomeWiFi",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        let directTransport = CurrentWiFiMockDirectSoftAPTransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: kitStore,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            directSoftAPTransport: directTransport,
            currentWiFiProvider: wifiProvider,
            timing: makeFastTiming()
        )

        // Connect camera so telemetry is .unknown initially.
        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .unknown)

        // 1. Connected-unknown recording state -> HARD REFUSAL.
        let unknownRun = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi",
            password: "Pass",
            saveAsDefaultShowWiFi: true
        )
        #expect(unknownRun == nil)
        #expect(store.currentWiFiCommissioning.state == .refused(.recordingStateUnknown(cameraNames: ["Action 6"])))
        #expect(transport.commissionCalls.isEmpty)
        #expect(!store.currentWiFiCommissioning.hasSavedPassword(forSSID: "HomeWiFi"))
        #expect(store.kit.showNetworkSSID == "SHOW")

        // 2. Confirmed active recording -> HARD REFUSAL.
        let handler = try #require(transport.frameHandlersByHost["192.168.1.90"])
        handler(makeRecordingStatusFrame(recording: true))
        #expect(session.telemetry.recording.isConfirmedRecording)

        let recordingRun = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi",
            password: "Pass"
        )
        #expect(recordingRun == nil)
        #expect(store.currentWiFiCommissioning.state == .refused(.recordingInProgress(cameraNames: ["Action 6"])))
        #expect(transport.commissionCalls.isEmpty)

        // Stop recording and disconnect so camera is safely idle.
        handler(makeRecordingStatusFrame(recording: false))
        #expect(session.telemetry.recording.isConfirmedStopped)
        store.disconnectCamera(cam.id)

        // 3. Direct SoftAP active -> HARD REFUSAL.
        let directSession = await store.directSoftAP.connectManualSoftAP(preferredVendor: .djiOsmo)
        #expect(directSession != nil)
        let softAPRun = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi",
            password: "Pass"
        )
        #expect(softAPRun == nil)
        #expect(store.currentWiFiCommissioning.state == .refused(.directSoftAPActive))
        #expect(transport.commissionCalls.isEmpty)
        await store.directSoftAP.disconnectDirectSoftAP()

        // 4. Ethernet-only route (en2 with no detected Wi-Fi SSID) -> HARD REFUSAL (.noLocalWiFi).
        wifiProvider.info = CurrentWiFiNetworkInfo(
            ssid: nil,
            localRoute: DJILANRoute(interfaceName: "en2", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
            locationAuthorization: .authorizedWhenInUse
        )
        let ethernetOnlyRun = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi",
            password: "Pass"
        )
        #expect(ethernetOnlyRun == nil)
        #expect(store.currentWiFiCommissioning.state == .refused(.noLocalWiFi))
        #expect(transport.commissionCalls.isEmpty)

        // 5. Cellular-only / no local Wi-Fi -> HARD REFUSAL.
        wifiProvider.info = CurrentWiFiNetworkInfo(
            ssid: nil,
            localRoute: nil,
            localIPv4: nil,
            locationAuthorization: .authorizedWhenInUse
        )
        transport.localIP = nil
        let cellularRun = await store.currentWiFiCommissioning.bringAllCameras(
            toSSID: "HomeWiFi",
            password: "Pass"
        )
        #expect(cellularRun == nil)
        #expect(store.currentWiFiCommissioning.state == .refused(.noLocalWiFi))
        #expect(transport.commissionCalls.isEmpty)
    }

    @Test("Warm-LAN cameras skip BLE while offline BLE cameras commission serially onto current Wi-Fi")
    @MainActor
    func warmLANSkipAndSerializedBLECommissionSelection() async throws {
        let camA = KitCamera(
            nickname: "Warm Already Connected",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            bleIdentifier: UUID(),
            stationIdentity: Data([0x00, 0x02, 0x41, 0x31]),
            lastKnownHost: "192.168.1.101"
        )
        let camB = KitCamera(
            nickname: "Warm Offline Reachable",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            bleIdentifier: UUID(),
            stationIdentity: Data([0x00, 0x02, 0x42, 0x32]),
            lastKnownHost: "192.168.1.102"
        )
        let bleC = UUID()
        let camC = KitCamera(
            nickname: "Needs BLE 1",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            modelId: DJIPocket4ProWake.pocket4ProModelID,
            bleIdentifier: bleC,
            bleAdvertisedName: "OsmoPocket4P-0001",
            lastKnownHost: "192.168.8.203"
        )
        let bleD = UUID()
        let camD = KitCamera(
            nickname: "Needs BLE 2",
            family: .djiStation,
            modelName: "Osmo Nano",
            modelId: 0x0019,
            bleIdentifier: bleD,
            bleAdvertisedName: "OsmoNano-0002",
            lastKnownHost: "192.168.8.204"
        )
        let camManualNoBLE = KitCamera(
            nickname: "Manual IP Only",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            bleIdentifier: nil,
            lastKnownHost: "192.168.8.205"
        )

        let kitStore = InMemoryShowKitStore(
            initial: ShowKit(
                showNetworkSSID: "SHOW",
                cameras: [camA, camB, camC, camD, camManualNoBLE]
            )
        )
        let secrets = InMemorySecretStore(initial: [
            StageControllerStore.showPasswordAccount: "ShowPass"
        ])
        let transport = CurrentWiFiMockStationTransport()
        transport.localIP = "192.168.1.50"
        transport.autoSendStoppedOnConnect = true
        transport.reachableHosts = ["192.168.1.101", "192.168.1.102"]
        transport.hostIdentityMap = [
            "192.168.1.101": Data([0x00, 0x02, 0x41, 0x31]),
            "192.168.1.102": Data([0x00, 0x02, 0x42, 0x32]),
        ]
        transport.commissionDelay = .milliseconds(15)
        transport.commissionResultsByBLEID[bleC] = .success(
            DJICommissionResult(verifiedHost: "192.168.1.103", stationIdentity: Data([0x00, 0x02, 0x43, 0x33]))
        )
        transport.commissionResultsByBLEID[bleD] = .success(
            DJICommissionResult(verifiedHost: "192.168.1.104", stationIdentity: Data([0x00, 0x02, 0x44, 0x34]))
        )

        let wifiProvider = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "Studio-5G",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: kitStore,
            secrets: secrets,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            currentWiFiProvider: wifiProvider,
            timing: makeFastTiming()
        )

        // Pre-connect camA and confirm STOPPED so it is warm on current LAN.
        await store.connectCamera(camA.id)
        let handlerA = try #require(transport.frameHandlersByHost["192.168.1.101"])
        handlerA(makeRecordingStatusFrame(recording: false))

        let report = try #require(
            await store.currentWiFiCommissioning.bringAllCameras(
                toSSID: "Studio-5G",
                password: "StudioSecretPassword"
            )
        )

        let outcomes = Dictionary(uniqueKeysWithValues: report.results.map { ($0.id, $0.outcome) })
        #expect(outcomes[camA.id] == .alreadyOnCurrentLAN(host: "192.168.1.101"))
        #expect(outcomes[camB.id] == .alreadyOnCurrentLAN(host: "192.168.1.102"))
        #expect(outcomes[camC.id] == .commissioned(host: "192.168.1.103"))
        #expect(outcomes[camD.id] == .commissioned(host: "192.168.1.104"))
        let manualSkipped: Bool
        if case .skippedUnsupported = outcomes[camManualNoBLE.id] {
            manualSkipped = true
        } else {
            manualSkipped = false
        }
        #expect(manualSkipped)

        // BLE was invoked ONLY for camC and camD (never camA/camB), strictly serialized (max 1 concurrent).
        #expect(transport.commissionCalls.count == 2)
        #expect(transport.commissionCalls.map(\.cameraID) == [bleC, bleD])
        #expect(transport.maxConcurrentCommissions == 1)
        #expect(report.alreadyOnLANCount == 2)
        #expect(report.commissionedCount == 2)
        #expect(report.skippedCount == 1)
        #expect(report.failedCount == 0)

        // Saved SHOW profile remained untouched.
        #expect(store.kit.showNetworkSSID == "SHOW")
        #expect(try store.loadShowNetworkPassword() == "ShowPass")
    }

    @Test("Codex #1 regression: STARTING (0x41) and STOPPING (0xC1) transitional 02/80 frames block all subsequent BLE joins")
    @MainActor
    func transitional0280FramesBetweenBLEOperationsBlockSubsequentJoins() async throws {
        for transitionByte in [UInt8(0x41), UInt8(0xC1)] {
            let camWarm = KitCamera(
                nickname: "Warm Cam",
                family: .djiStation,
                modelName: "Osmo Pocket 3",
                modelId: 0x0020,
                bleIdentifier: UUID(),
                stationIdentity: Data([0x00, 0x02, 0x57, 0x31]),
                lastKnownHost: "192.168.1.101"
            )
            let ble1 = UUID()
            let camBLE1 = KitCamera(
                nickname: "BLE Cam 1",
                family: .djiStation,
                modelName: "Osmo Action 6",
                modelId: 0x0018,
                bleIdentifier: ble1
            )
            let ble2 = UUID()
            let camBLE2 = KitCamera(
                nickname: "BLE Cam 2",
                family: .djiStation,
                modelName: "Osmo Nano",
                modelId: 0x0019,
                bleIdentifier: ble2
            )

            let transport = CurrentWiFiMockStationTransport()
            transport.localIP = "192.168.1.50"
            transport.autoSendStoppedOnConnect = true
            transport.reachableHosts = ["192.168.1.101"]
            transport.hostIdentityMap = ["192.168.1.101": Data([0x00, 0x02, 0x57, 0x31])]
            transport.commissionResultsByBLEID[ble1] = .success(
                DJICommissionResult(verifiedHost: "192.168.1.102", stationIdentity: Data([0x00, 0x02, 0x42, 0x31]))
            )
            transport.commissionResultsByBLEID[ble2] = .success(
                DJICommissionResult(verifiedHost: "192.168.1.103", stationIdentity: Data([0x00, 0x02, 0x42, 0x32]))
            )
            // After BLE Cam 1 completes, Warm Cam enters STARTING (0x41) or STOPPING (0xC1).
            transport.onCommissionCompleted = { [weak transport] completedBLEID in
                guard completedBLEID == ble1,
                      let handler = transport?.frameHandlersByHost["192.168.1.101"]
                else { return }
                handler(makeStatus0280Frame(stateByte0: transitionByte))
            }

            let wifiProvider = MockCurrentWiFiNetworkProvider(
                info: CurrentWiFiNetworkInfo(
                    ssid: "Studio-5G",
                    localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
                    locationAuthorization: .authorizedWhenInUse
                )
            )
            let store = StageControllerStore(
                transport: transport,
                persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camWarm, camBLE1, camBLE2])),
                secrets: InMemorySecretStore(),
                takeSidecars: InMemoryShowTakeSidecarStore(),
                currentWiFiProvider: wifiProvider,
                timing: makeFastTiming()
            )

            let report = try #require(
                await store.currentWiFiCommissioning.bringAllCameras(
                    toSSID: "Studio-5G",
                    password: "StudioPassword"
                )
            )

            // BLE Cam 2 must NEVER be commissioned after transitional 0x41/0xC1 arrived on Warm Cam!
            #expect(transport.commissionCalls.map(\.cameraID) == [ble1])
            #expect(report.wasCancelledForRecording)
            if case .cancelled = store.currentWiFiCommissioning.state {
                // Expected cancelled state due to recording transition.
            } else {
                Issue.record("Expected cancelled state after transitional 02/80 frame, got \(store.currentWiFiCommissioning.state)")
            }
        }
    }

    @Test("Codex #2, #5, #8, #9, #11 regressions: single-run guard, SSID mismatch, scoped BLE discovery, permanent LAN failure, and user cancel state")
    @MainActor
    func adversarialHardeningRegressions() async throws {
        // 1. Concurrent run guard reserves ownership synchronously before first await (Codex #2).
        let ble1 = UUID()
        let cam1 = KitCamera(nickname: "Cam 1", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, bleIdentifier: ble1)
        let transport = CurrentWiFiMockStationTransport()
        transport.localIP = "192.168.1.50"
        transport.autoSendStoppedOnConnect = true
        transport.commissionResultsByBLEID[ble1] = .success(
            DJICommissionResult(verifiedHost: "192.168.1.110", stationIdentity: Data([0x00, 0x02, 0x43, 0x31]))
        )
        let wifiProvider = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "NetA",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        wifiProvider.fetchDelay = .milliseconds(30)
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam1])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            currentWiFiProvider: wifiProvider,
            timing: makeFastTiming()
        )

        async let run1 = store.currentWiFiCommissioning.bringAllCameras(toSSID: "NetA", password: "PassA")
        async let run2 = store.currentWiFiCommissioning.bringAllCameras(toSSID: "NetA", password: "PassA")
        let (r1, r2) = await (run1, run2)
        #expect((r1 == nil) != (r2 == nil))
        #expect(transport.commissionCalls.count == 1)

        // 2. Target SSID mismatch against detected Wi-Fi refuses BEFORE vault save or BLE (Codex #5).
        wifiProvider.fetchDelay = .zero
        wifiProvider.info = CurrentWiFiNetworkInfo(
            ssid: "NetB",
            localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
            locationAuthorization: .authorizedWhenInUse
        )
        store.disconnectCamera(cam1.id)
        transport.reachableHosts.removeAll()
        let mismatchRun = await store.currentWiFiCommissioning.bringAllCameras(toSSID: "NetA", password: "WrongNetPassword")
        #expect(mismatchRun == nil)
        if case .failed(let msg) = store.currentWiFiCommissioning.state {
            #expect(msg.contains("NetB"))
        } else {
            Issue.record("Expected failed state on SSID mismatch")
        }
        #expect(try store.currentWiFiCommissioning.readSavedPassword(forSSID: "NetA") == "PassA")
        #expect(transport.commissionCalls.count == 1)

        // 3. Stale unsaved BLE discoveries are NOT commissioned unless explicitly selected (Codex #8).
        let staleUnsavedBLE = DJIDiscoveredCamera(id: UUID(), name: "OsmoNano-STALE", modelName: "Osmo Nano", modelId: 0x0019)
        let scopedTransport = CurrentWiFiMockStationTransport()
        scopedTransport.localIP = "192.168.1.50"
        let scopedCoordinator = BringAllToCurrentWiFiCoordinator(
            vault: WiFiSSIDCredentialVault(secrets: InMemorySecretStore()),
            networkProvider: wifiProvider,
            transport: scopedTransport,
            kitCamerasProvider: { [] },
            discoveredCamerasProvider: { [staleUnsavedBLE] },
            initialTelemetryWaitTimeout: .milliseconds(20)
        )
        let withoutSelection = try #require(
            await scopedCoordinator.bringAllCameras(toSSID: "NetB", password: "PassB")
        )
        #expect(withoutSelection.results.isEmpty)
        #expect(scopedTransport.commissionCalls.isEmpty)

        scopedTransport.commissionResultsByBLEID[staleUnsavedBLE.id] = .success(
            DJICommissionResult(verifiedHost: "192.168.1.150", stationIdentity: Data([0x00, 0x02, 0x4E, 0x31]))
        )
        let withExplicitSelection = try #require(
            await scopedCoordinator.bringAllCameras(
                toSSID: "NetB",
                password: "PassB",
                includeDiscoveredBLEIDs: [staleUnsavedBLE.id]
            )
        )
        #expect(withExplicitSelection.commissionedCount == 1)
        #expect(scopedTransport.commissionCalls.map(\.cameraID) == [staleUnsavedBLE.id])

        // 4. Permanent LAN failure (.unsupportedSubnet) skips BLE fallback (Codex #9).
        let bleSub = UUID()
        let camSub = KitCamera(
            nickname: "Subnet Cam",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            bleIdentifier: bleSub,
            stationIdentity: Data([0x00, 0x02, 0x53, 0x31])
        )
        let subnetTransport = CurrentWiFiMockStationTransport()
        subnetTransport.localIP = "10.0.0.5"
        subnetTransport.discoverError = DJIStationError.unsupportedSubnet(interface: "en0", address: "10.0.0.5", netmask: "255.0.0.0")
        let subnetWiFi = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "HugeCorpWiFi",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "10.0.0.5", netmask: "255.0.0.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        let subnetStore = StageControllerStore(
            transport: subnetTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camSub])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            currentWiFiProvider: subnetWiFi,
            timing: makeFastTiming()
        )
        let subnetReport = try #require(
            await subnetStore.currentWiFiCommissioning.bringAllCameras(toSSID: "HugeCorpWiFi", password: "Pass")
        )
        #expect(subnetTransport.commissionCalls.isEmpty)
        #expect(subnetReport.failedCount == 1)

        // 5. User cancellation produces .cancelled state & .cancelled outcomes (never green .completed or .skippedRecording) (Codex #11).
        let cancelBLE1 = UUID()
        let cancelBLE2 = UUID()
        let cancelCam1 = KitCamera(nickname: "Cancel 1", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, bleIdentifier: cancelBLE1)
        let cancelCam2 = KitCamera(nickname: "Cancel 2", family: .djiStation, modelName: "Osmo Nano", modelId: 0x0019, bleIdentifier: cancelBLE2)
        let cancelTransport = CurrentWiFiMockStationTransport()
        cancelTransport.localIP = "192.168.1.50"
        cancelTransport.commissionDelay = .milliseconds(40)
        cancelTransport.commissionResultsByBLEID[cancelBLE1] = .success(
            DJICommissionResult(verifiedHost: "192.168.1.140", stationIdentity: Data([0x00, 0x02, 0x43, 0x31]))
        )
        let cancelCoordinator = BringAllToCurrentWiFiCoordinator(
            vault: WiFiSSIDCredentialVault(secrets: InMemorySecretStore()),
            networkProvider: wifiProvider,
            transport: cancelTransport,
            kitCamerasProvider: { [cancelCam1, cancelCam2] },
            initialTelemetryWaitTimeout: .milliseconds(20)
        )
        cancelTransport.onCommissionStarted = { [weak cancelCoordinator] _ in
            cancelCoordinator?.cancelActiveRun()
        }
        let cancelReport = try #require(
            await cancelCoordinator.bringAllCameras(toSSID: "NetB", password: "PassB")
        )
        #expect(cancelReport.wasCancelledByUser)
        #expect(!cancelReport.wasCancelledForRecording)
        #expect(cancelReport.cancelledCount == 2)
        #expect(cancelReport.skippedCount == 0)
        if case .cancelled = cancelCoordinator.state {
            // Expected distinct cancelled state.
        } else {
            Issue.record("Expected .cancelled run state, got \(cancelCoordinator.state)")
        }
    }

    @Test("Pre-flight warnings flag Pocket 4 Pro DFS channels, guest Wi-Fi, post-join isolation, and missing Location permission")
    @MainActor
    func preFlightAndPostJoinWarnings() async throws {
        let p4p = CurrentWiFiCameraPreFlightSnapshot(
            cameraID: UUID(),
            nickname: "Stage Wide",
            modelName: "Osmo Pocket 4 Pro",
            modelId: DJIPocket4ProWake.pocket4ProModelID,
            isConnected: false,
            lastKnownHost: "192.168.8.201",
            recording: .unknown,
            hasBLEIdentifier: true
        )

        // 1. Explicit 5 GHz DFS channel 100 + Guest SSID + subnet mismatch.
        let dfsNetwork = CurrentWiFiNetworkInfo(
            ssid: "Hotel-Guest-5G",
            localRoute: DJILANRoute(interfaceName: "en0", ipv4: "10.0.50.12", netmask: "255.255.255.0"),
            channel: 100,
            band: .band5GHz,
            locationAuthorization: .authorizedWhenInUse
        )
        let warnings = CurrentWiFiCommissionPolicy.warnings(
            networkInfo: dfsNetwork,
            targetSSID: "Hotel-Guest-5G",
            savedShowSSID: "SHOW",
            cameras: [p4p]
        )
        let hasExplicitDFS = warnings.contains { warning in
            if case .pocket4ProDFSChannel(let ch, _) = warning { return ch == 100 }
            return false
        }
        let hasGuestIsolation = warnings.contains { warning in
            if case .clientIsolationSuspected = warning { return true }
            return false
        }
        let hasSubnetNotice = warnings.contains { warning in
            if case .subnetDiffersFromSavedShow = warning { return true }
            return false
        }
        #expect(hasExplicitDFS)
        #expect(hasGuestIsolation)
        #expect(hasSubnetNotice)

        // 2. Known non-DFS channel 149 produces NO DFS warning.
        let nonDFSNetwork = CurrentWiFiNetworkInfo(
            ssid: "VenueClean5G",
            localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.8.10", netmask: "255.255.255.0"),
            channel: 149,
            band: .band5GHz,
            locationAuthorization: .authorizedWhenInUse
        )
        let nonDFSWarnings = CurrentWiFiCommissionPolicy.warnings(
            networkInfo: nonDFSNetwork,
            targetSSID: "VenueClean5G",
            savedShowSSID: "SHOW",
            cameras: [p4p]
        )
        let hasAnyDFS = nonDFSWarnings.contains { warning in
            if case .pocket4ProDFSChannel = warning { return true }
            return false
        }
        #expect(!hasAnyDFS)

        // 3. Unknown channel on unfamiliar router surfaces general Pocket 4 Pro DFS advisory + missing SSID permission prompt.
        let unknownChannelNetwork = CurrentWiFiNetworkInfo(
            ssid: nil,
            localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.20", netmask: "255.255.255.0"),
            channel: nil,
            band: .unknown,
            locationAuthorization: .notDetermined,
            ssidUnavailableReason: "Allow Location permission to auto-detect Wi-Fi SSID."
        )
        let advisoryWarnings = CurrentWiFiCommissionPolicy.warnings(
            networkInfo: unknownChannelNetwork,
            targetSSID: "HomeRouter5G",
            savedShowSSID: "SHOW",
            cameras: [p4p]
        )
        let hasGeneralDFS = advisoryWarnings.contains { warning in
            if case .pocket4ProDFSChannel(let ch, _) = warning { return ch == nil }
            return false
        }
        let hasLocationPromptHint = advisoryWarnings.contains { warning in
            if case .ssidAutoDetectionUnavailable(_, let canRequest) = warning { return canRequest }
            return false
        }
        #expect(hasGeneralDFS)
        #expect(hasLocationPromptHint)

        // 4. Post-join zero reachable hosts triggers client isolation warning.
        let bleID = UUID()
        let isolatedCam = KitCamera(
            nickname: "Isolated Cam",
            family: .djiStation,
            modelName: "Osmo Action 6",
            modelId: 0x0018,
            bleIdentifier: bleID
        )
        let transport = CurrentWiFiMockStationTransport()
        transport.localIP = "172.16.4.25"
        transport.commissionResultsByBLEID[bleID] = .success(
            DJICommissionResult(verifiedHost: nil, stationIdentity: Data([0x00, 0x02, 0x49, 0x53]))
        )
        let wifiProvider = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "CoffeeShop5G",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "172.16.4.25", netmask: "255.255.255.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [isolatedCam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            currentWiFiProvider: wifiProvider,
            timing: makeFastTiming()
        )
        let report = try #require(
            await store.currentWiFiCommissioning.bringAllCameras(
                toSSID: "CoffeeShop5G",
                password: "SomePassword"
            )
        )
        #expect(report.failedCount == 1)
        let hasPostJoinIsolation = report.warnings.contains { warning in
            if case .clientIsolationSuspected = warning { return true }
            return false
        }
        #expect(hasPostJoinIsolation)
    }

    @Test("Zero credential leakage in error diagnostics, reports, and SessionLogStore")
    @MainActor
    func zeroCredentialLeakageInLogsAndErrors() async throws {
        let tempLogURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-currentwifi-test-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: tempLogURL) }

        let logStore = SessionLogStore(fileURL: tempLogURL)
        let secretPassphrase = "UltraSecretWiFiPassphrase!98765"
        let bleID = UUID()
        let cam = KitCamera(
            nickname: "Stage Cam",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0020,
            bleIdentifier: bleID
        )
        let transport = CurrentWiFiMockStationTransport()
        transport.localIP = "192.168.1.50"
        transport.commissionResultsByBLEID[bleID] = .failure(
            LeakingTransportError(raw: "BLE join failed while using password \(secretPassphrase) on router")
        )
        let wifiProvider = MockCurrentWiFiNetworkProvider(
            info: CurrentWiFiNetworkInfo(
                ssid: "PrivateStudioWiFi",
                localRoute: DJILANRoute(interfaceName: "en0", ipv4: "192.168.1.50", netmask: "255.255.255.0"),
                locationAuthorization: .authorizedWhenInUse
            )
        )
        let secrets = InMemorySecretStore()
        let coordinator = BringAllToCurrentWiFiCoordinator(
            vault: WiFiSSIDCredentialVault(secrets: secrets),
            networkProvider: wifiProvider,
            transport: transport,
            kitCamerasProvider: { [cam] },
            safetySnapshotsProvider: {
                [
                    CurrentWiFiCameraPreFlightSnapshot(
                        cameraID: cam.id,
                        nickname: cam.nickname,
                        modelName: cam.modelName,
                        modelId: cam.modelId,
                        isConnected: false,
                        recording: .unknown,
                        hasBLEIdentifier: true
                    )
                ]
            },
            initialTelemetryWaitTimeout: .milliseconds(20),
            logStore: logStore
        )

        let report = try #require(
            await coordinator.bringAllCameras(
                toSSID: "PrivateStudioWiFi",
                password: secretPassphrase
            )
        )
        logStore.flush()

        #expect(report.failedCount == 1)
        if case .failed(let message) = report.results.first?.outcome {
            #expect(!message.contains(secretPassphrase))
            #expect(message.contains("<redacted>"))
        } else {
            Issue.record("Expected failed outcome")
        }
        #expect(!report.summaryText.contains(secretPassphrase))

        let logContents = try String(contentsOf: tempLogURL, encoding: .utf8)
        #expect(!logContents.contains(secretPassphrase))
        #expect(logContents.contains("PrivateStudioWiFi"))
    }
}
