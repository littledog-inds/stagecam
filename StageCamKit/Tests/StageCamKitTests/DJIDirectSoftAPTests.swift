import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class DirectSoftAPTestDatalink: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [Duml.Frame] = []
    private var nextSeq: UInt16 = 0x6000

    init(host: String) {
        self.host = host
    }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        sentFrames.append(frame)
        let seq = nextSeq
        nextSeq &+= 1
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
private final class DirectSoftAPMockStationTransport: DJIStationTransport {
    var localIP: String? = "192.168.8.175"
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var commissionCalls = 0
    var restoreCalls = 0

    func localStationAddress() -> String? { localIP }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = DirectSoftAPTestDatalink(host: host)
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
        commissionCalls += 1
        return DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool {
        restoreCalls += 1
        return true
    }
}

@MainActor
private final class MockDirectSoftAPTransport: DirectSoftAPTransport {
    var bleCredentialsToReturn = DirectSoftAPCredentials(
        ssid: "OsmoAction6-4F2A",
        passphrase: "SuperSecretSoftAPPass99",
        wpa3: false,
        stationIdentity: Data([0x00, 0x05, 0x4F, 0x73, 0x6D, 0x6F, 0x36])
    )
    var bleReadError: Error?
    var onBeforeBLECredentialsReturn: (@MainActor () -> Void)?
    var hotspotJoinError: Error?
    var joinedLocalIPToReturn: String? = "192.168.2.2"
    var localIPv4s: [String] = []
    var currentSSIDValue: String?
    var reachableGateways: [String: Bool] = [
        "192.168.2.1": true,
        "192.168.42.1": true,
    ]
    var openDatalinkError: Error?
    var emitStoppedStatusOnDirectConnect = true

    private(set) var bleReadCalls: [DJIDiscoveredCamera] = []
    private(set) var joinedHotspots: [(ssid: String, passphrase: String, wpa3: Bool)] = []
    private(set) var removedHotspotSSIDs: [String] = []
    private(set) var probedGateways: [(host: String, vendor: DirectSoftAPVendor)] = []
    private(set) var openedDirectHosts: [String] = []
    private(set) var openedHandles: [DirectSoftAPTestDatalink] = []

    func readSoftAPCredentialsOverBLE(
        camera: DJIDiscoveredCamera,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials {
        bleReadCalls.append(camera)
        progress("Reading SoftAP credentials over BLE…")
        if let bleReadError {
            throw bleReadError
        }
        onBeforeBLECredentialsReturn?()
        return bleCredentialsToReturn
    }

    func joinTemporaryHotspot(
        ssid: String,
        passphrase: String,
        wpa3: Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> String? {
        joinedHotspots.append((ssid: ssid, passphrase: passphrase, wpa3: wpa3))
        progress("Joining \(ssid)…")
        if let hotspotJoinError {
            throw hotspotJoinError
        }
        if let joinedLocalIPToReturn {
            localIPv4s = [joinedLocalIPToReturn]
        }
        currentSSIDValue = ssid
        return joinedLocalIPToReturn
    }

    func removeTemporaryHotspot(ssid: String) async {
        removedHotspotSSIDs.append(ssid)
        localIPv4s = []
        if currentSSIDValue == ssid {
            currentSSIDValue = nil
        }
    }

    func currentLocalIPv4Addresses() -> [String] {
        localIPv4s
    }

    func currentWiFiSSID() async -> String? {
        currentSSIDValue
    }

    func probeDirectGateway(_ host: String, vendor: DirectSoftAPVendor) async -> Bool {
        probedGateways.append((host: host, vendor: vendor))
        return reachableGateways[host] ?? false
    }

    func openDirectDJIDatalink(
        host: String,
        model: CameraModel,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        openedDirectHosts.append(host)
        if let openDatalinkError {
            throw openDatalinkError
        }
        let handle = DirectSoftAPTestDatalink(host: host)
        openedHandles.append(handle)
        if emitStoppedStatusOnDirectConnect {
            Task { @MainActor in
                onFrame(makeDirectStatusFrame(recording: false))
            }
        }
        return handle
    }
}

private final class DirectSoftAPInMemoryKitStore: ShowKitPersistence, @unchecked Sendable {
    var kit: ShowKit
    private(set) var saveCount = 0

    init(_ kit: ShowKit) {
        self.kit = kit
    }

    func load() throws -> ShowKit { kit }

    func save(_ kit: ShowKit) throws {
        saveCount += 1
        self.kit = kit
    }
}

private final class DirectSoftAPInMemorySecretStore: SecretStore, @unchecked Sendable {
    var secrets: [String: String]
    private(set) var writeCount = 0
    private(set) var deleteCount = 0

    init(_ initial: [String: String] = [:]) {
        self.secrets = initial
    }

    func readSecret(account: String) throws -> String? { secrets[account] }

    func writeSecret(_ value: String, account: String) throws {
        writeCount += 1
        secrets[account] = value
    }

    func deleteSecret(account: String) throws {
        deleteCount += 1
        secrets.removeValue(forKey: account)
    }
}

private final class DirectSoftAPMockOffloadTransport: MediaOffloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    var listedHosts: [String] = []
    var downloadHosts: [String] = []
    var clipsToReturn: [CameraMediaClip] = []

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] {
        let host = session.connectedHost ?? ""
        lock.withLock { listedHosts.append(host) }
        return lock.withLock {
            clipsToReturn.map { clip in
                var copy = clip
                copy.cameraID = session.cameraID
                copy.cameraNickname = session.camera.nickname
                return copy
            }
        }
    }

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        lock.withLock { downloadHosts.append(host) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DirectSoftAPTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appendingPathComponent(clip.exportFileName(for: quality))
        let payload = Data(repeating: 0xAB, count: 2048)
        try payload.write(to: fileURL)
        onProgress(MediaTransferProgress(bytesWritten: UInt64(payload.count), totalBytesExpected: UInt64(payload.count)))
        return MediaDownloadOutcome(
            localFileURL: fileURL,
            bytesWritten: UInt64(payload.count),
            resolvedStorageSlot: 0
        )
    }
}

private func makeDirectStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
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

// MARK: - Test Suite

@Suite("Direct Camera Wi-Fi (SoftAP) Mode")
struct DJIDirectSoftAPTests {

    // MARK: 1. Hard Active-Recording Guardrail

    @Test("Policy refuses entry when any camera is actively recording or connected-unknown")
    func policyEnforcesHardRecordingGuardrail() {
        let camA = UUID()
        let camB = UUID()

        // Confirmed recording blocks entry.
        let recordingBlock = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped),
            DirectSoftAPCameraSnapshot(cameraID: camB, nickname: "Close-up", isConnected: true, recording: .recording(elapsedSeconds: 42)),
        ])
        #expect(recordingBlock == .recordingInProgress(cameraNames: ["Close-up"]))

        // Connected with `.unknown` recording state blocks entry.
        let unknownBlock = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped),
            DirectSoftAPCameraSnapshot(cameraID: camB, nickname: "Nano", isConnected: true, recording: .unknown),
        ])
        #expect(unknownBlock == .recordingStateUnknown(cameraNames: ["Nano"]))

        // Offline/disconnected cameras with `.unknown` state do NOT block router-free bench mode.
        let allowed = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: false, recording: .unknown),
            DirectSoftAPCameraSnapshot(cameraID: camB, nickname: "Close-up", isConnected: true, recording: .stopped),
        ])
        #expect(allowed == nil)
    }

    @Test("Coordinator strictly refuses BLE and Manual SoftAP entry when kit camera is recording or connected-unknown")
    @MainActor
    func coordinatorRefusesEntryWhenRecordingOrConnectedUnknown() async {
        let camID = UUID()
        var kit = ShowKit(showNetworkSSID: "SHOW")
        kit.cameras = [
            KitCamera(id: camID, nickname: "Action 6", family: .djiStation, modelName: "Osmo Action 6", modelId: 0x0018, lastKnownHost: "192.168.8.101")
        ]
        let kitStore = DirectSoftAPInMemoryKitStore(kit)
        let secretStore = DirectSoftAPInMemorySecretStore([
            StageControllerStore.showPasswordAccount: "ShowPassphrase2026!"
        ])
        let stationTransport = DirectSoftAPMockStationTransport()
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.localIPv4s = ["192.168.2.2"]

        let store = StageControllerStore(
            transport: stationTransport,
            persistence: kitStore,
            secrets: secretStore,
            directSoftAPTransport: softAPTransport
        )
        let session = try! #require(store.sessions[camID])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)

        // Connected with `.unknown` recording state (no 02/80 received yet) MUST block both paths.
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording == .unknown)
        #expect(store.directSoftAP.isBlockedByRecording)

        let discovered = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        let bleWhileUnknown = await store.directSoftAP.joinViaBLE(camera: discovered)
        #expect(bleWhileUnknown == nil)
        #expect(softAPTransport.bleReadCalls.isEmpty)
        #expect(softAPTransport.joinedHotspots.isEmpty)
        let failedUnknown = store.directSoftAP.state.failureMessage?.contains("unknown") == true
        #expect(failedUnknown)

        let manualWhileUnknown = await store.directSoftAP.connectManualSoftAP(preferredVendor: .djiOsmo)
        #expect(manualWhileUnknown == nil)
        #expect(softAPTransport.probedGateways.isEmpty)

        // Transition to confirmed recording MUST also block both paths.
        stationTransport.onFrameByHost["192.168.8.101"]?(makeDirectStatusFrame(recording: true))
        #expect(session.telemetry.recording.isConfirmedRecording)

        let bleWhileRecording = await store.directSoftAP.joinViaBLE(camera: discovered)
        #expect(bleWhileRecording == nil)
        #expect(softAPTransport.bleReadCalls.isEmpty)
        #expect(softAPTransport.joinedHotspots.isEmpty)
        let failedRecording = store.directSoftAP.state.failureMessage?.contains("recording") == true
        #expect(failedRecording)

        let manualWhileRecording = await store.directSoftAP.connectManualSoftAP(preferredVendor: .djiOsmo)
        #expect(manualWhileRecording == nil)
        #expect(softAPTransport.probedGateways.isEmpty)
    }

    @Test("Coordinator aborts BLE Auto-Join before hotspot switch if recording starts mid-BLE read")
    @MainActor
    func bleAutoJoinReChecksRecordingGuardrailBeforeHotspotApply() async {
        let camID = UUID()
        var snapshots: [DirectSoftAPCameraSnapshot] = [
            DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .stopped)
        ]
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.onBeforeBLECredentialsReturn = {
            snapshots = [
                DirectSoftAPCameraSnapshot(
                    cameraID: camID,
                    nickname: "Stage Wide",
                    isConnected: true,
                    recording: .recording(elapsedSeconds: 3)
                )
            ]
        }
        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { snapshots },
            logStore: nil
        )
        let discovered = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        let result = await coordinator.joinViaBLE(camera: discovered)

        #expect(result == nil)
        #expect(softAPTransport.bleReadCalls.count == 1)
        #expect(softAPTransport.joinedHotspots.isEmpty)
        #expect(coordinator.temporaryJoinedSSID == nil)
        let hasRecordingReason = coordinator.state.failureMessage?.contains("Stage Wide") == true
        #expect(hasRecordingReason)
    }

    // MARK: 2. BLE Auto-Join, Zero SHOW Credential Leakage & Clean Teardown

    @Test("BLE Auto-Join connects direct SoftAP, redacts passphrase, leaves SHOW credentials untouched, and tears down cleanly")
    @MainActor
    func bleAutoJoinFullLifecycleAndTeardown() async {
        let savedCamID = UUID()
        let bleID = UUID()
        var kit = ShowKit(showNetworkSSID: "SHOW_5GHZ")
        kit.cameras = [
            KitCamera(
                id: savedCamID,
                nickname: "Stage Action 6",
                family: .djiStation,
                modelName: "Osmo Action 6",
                modelId: 0x0018,
                bleIdentifier: bleID,
                lastKnownHost: "192.168.8.120"
            )
        ]
        let kitStore = DirectSoftAPInMemoryKitStore(kit)
        let secretStore = DirectSoftAPInMemorySecretStore([
            StageControllerStore.showPasswordAccount: "OriginalShowSecret!"
        ])
        let stationTransport = DirectSoftAPMockStationTransport()
        let softAPTransport = MockDirectSoftAPTransport()

        let store = StageControllerStore(
            transport: stationTransport,
            persistence: kitStore,
            secrets: secretStore,
            directSoftAPTransport: softAPTransport
        )
        let initialKitSnapshot = store.kit
        let initialSaveCount = kitStore.saveCount

        // Verify credentials description redacts passphrase.
        let credsDescription = softAPTransport.bleCredentialsToReturn.description
        #expect(!credsDescription.contains("SuperSecretSoftAPPass99"))
        #expect(credsDescription.contains("<redacted>"))

        let discovered = DJIDiscoveredCamera(
            id: bleID,
            name: "OsmoAction6-4F2A",
            modelName: "Osmo Action 6",
            modelId: 0x0018
        )
        let connected = await store.directSoftAP.joinViaBLE(camera: discovered)
        let directSession = try! #require(connected)

        #expect(directSession.vendor == .djiOsmo)
        #expect(directSession.gatewayHost == "192.168.2.1")
        #expect(directSession.localIPv4 == "192.168.2.2")
        #expect(directSession.cameraName == "Stage Action 6")
        #expect(directSession.matchedKitCameraID == savedCamID)
        #expect(directSession.joinPath == .bleAutoJoin(bleIdentifier: bleID, ssid: "OsmoAction6-4F2A", wpa3: false))
        #expect(store.directSoftAP.temporaryJoinedSSID == "OsmoAction6-4F2A")
        #expect(store.directSoftAP.state == .connected(directSession))
        #expect(store.activeDirectDJISession != nil)
        #expect(store.activeDirectDJISession?.connectedHost == "192.168.2.1")

        // Verify zero SHOW credential leakage or mutation.
        #expect(stationTransport.commissionCalls == 0)
        #expect(store.kit == initialKitSnapshot)
        #expect(kitStore.saveCount == initialSaveCount)
        #expect(secretStore.writeCount == 0)
        #expect(secretStore.deleteCount == 0)
        #expect(try! secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == "OriginalShowSecret!")
        #expect(softAPTransport.joinedHotspots.count == 1)
        #expect(softAPTransport.joinedHotspots.first?.ssid == "OsmoAction6-4F2A")
        #expect(softAPTransport.openedDirectHosts == ["192.168.2.1"])

        // Verify live preview & media offload visibility without polluting saved kit roster.
        #expect(store.orderedSessions.count == 1)
        #expect(store.mediaOffloadSessions.count == 2)
        #expect(store.mediaOffloadSessions.first?.cameraID == directSession.id)
        #expect(store.previewSession(for: directSession.id) != nil)

        // Clean teardown: removes temporary hotspot configuration and NEVER sends stop-record.
        let directHandle = try! #require(softAPTransport.openedHandles.first)
        await store.directSoftAP.disconnectDirectSoftAP()

        #expect(store.directSoftAP.state == .idle)
        #expect(store.directSoftAP.temporaryJoinedSSID == nil)
        #expect(store.activeDirectDJISession == nil)
        #expect(directHandle.isClosed)
        let sentStopFrame = directHandle.sentFrames.contains(where: { $0.cmdSet == 0x02 && $0.cmdId == 0x02 && $0.payload == [0x00] })
        #expect(!sentStopFrame)
        #expect(softAPTransport.removedHotspotSSIDs == ["OsmoAction6-4F2A"])
        #expect(store.mediaOffloadSessions.count == 1)
        #expect(store.kit == initialKitSnapshot)
        #expect(try! secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == "OriginalShowSecret!")
    }

    @Test("BLE Auto-Join never writes SoftAP passphrase into SessionLogStore")
    @MainActor
    func bleAutoJoinNeverLogsPassphrase() async {
        let tempLogURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DirectSoftAPLogTest-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: tempLogURL) }

        let logStore = SessionLogStore(fileURL: tempLogURL)
        let softAPTransport = MockDirectSoftAPTransport()
        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: logStore
        )
        let discovered = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        _ = await coordinator.joinViaBLE(camera: discovered)
        await coordinator.disconnectDirectSoftAP()

        let logContents = (try? String(contentsOf: tempLogURL, encoding: .utf8)) ?? ""
        #expect(!logContents.isEmpty)
        #expect(!logContents.contains("SuperSecretSoftAPPass99"))
        #expect(logContents.contains("OsmoAction6-4F2A"))
    }

    @Test("BLE Auto-Join removes temporary hotspot configuration if direct datalink fails after Wi-Fi join")
    @MainActor
    func bleAutoJoinCleansUpTemporaryHotspotOnDatalinkFailure() async {
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.openDatalinkError = DirectSoftAPError.datalinkFailed("UDP 9004 handshake timed out")

        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: nil
        )
        let discovered = DJIDiscoveredCamera(id: UUID(), name: "OsmoPocket3-9A11", modelName: "Osmo Pocket 3", modelId: 0x0014)
        let session = await coordinator.joinViaBLE(camera: discovered)

        #expect(session == nil)
        #expect(coordinator.activeDJISession == nil)
        #expect(coordinator.temporaryJoinedSSID == nil)
        #expect(softAPTransport.removedHotspotSSIDs == ["OsmoAction6-4F2A"])
        let hasFailure = coordinator.state.failureMessage != nil
        #expect(hasFailure)
    }

    // MARK: 3. Manual-Join Fallback Route Resolution & Media Offload Integration

    @Test("Route resolver accurately maps DJI 192.168.2.x and Insta360 Luna 192.168.42.x and rejects non-SoftAP IPs")
    func routeResolverDetectsSoftAPSubnets() {
        let djiRoute = DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.8.175", "192.168.2.4"])
        #expect(djiRoute == DirectSoftAPRoute(vendor: .djiOsmo, gatewayHost: "192.168.2.1", localIPv4: "192.168.2.4"))

        let lunaRoute = DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.42.10"])
        #expect(lunaRoute == DirectSoftAPRoute(vendor: .insta360Luna, gatewayHost: "192.168.42.1", localIPv4: "192.168.42.10"))

        // Rejects gateway .1, network .0, broadcast .255, leading zeros, and SHOW router subnets.
        #expect(DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.2.1", "192.168.2.0", "192.168.2.255", "192.168.42.01", "192.168.8.175"]) == nil)

        // Manual resolution with explicit preferred vendor falls back to probing the gateway directly.
        let explicitFallback = DirectSoftAPRouteResolver.resolveManualRoute(localIPv4s: [], preferredVendor: .djiOsmo)
        #expect(explicitFallback == DirectSoftAPRoute(vendor: .djiOsmo, gatewayHost: "192.168.2.1", localIPv4: nil))
    }

    @Test("Manual-join DJI SoftAP (192.168.2.1) feeds into MediaOffloadCoordinator without BLE or hotspot removal on disconnect")
    @MainActor
    func manualJoinDJIFeedsMediaOffloadAndDoesNotRemoveHotspotConfig() async {
        let kitStore = DirectSoftAPInMemoryKitStore(ShowKit(showNetworkSSID: "SHOW"))
        let secretStore = DirectSoftAPInMemorySecretStore([
            StageControllerStore.showPasswordAccount: "ShowPass!"
        ])
        let stationTransport = DirectSoftAPMockStationTransport()
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.localIPv4s = ["192.168.2.3"]
        softAPTransport.currentSSIDValue = "OsmoPocket3-8821"

        let offloadTransport = DirectSoftAPMockOffloadTransport()
        offloadTransport.clipsToReturn = [
            CameraMediaClip(
                fileName: "DJI_0001.MP4",
                remotePath: "/DCIM/DJI_001/DJI_0001.MP4",
                proxyPath: "/DCIM/DJI_001/DJI_0001.LRF",
                sizeBytes: 120_000_000,
                proxySizeBytes: 2_048,
                durationSeconds: 30,
                storageSlot: 0,
                storageKnown: true,
                cameraID: UUID(),
                cameraNickname: "Temp"
            )
        ]

        let store = StageControllerStore(
            transport: stationTransport,
            persistence: kitStore,
            secrets: secretStore,
            mediaOffloadTransport: offloadTransport,
            directSoftAPTransport: softAPTransport,
            availableStorageProvider: { 32_000_000_000 }
        )

        let connected = await store.directSoftAP.connectManualSoftAP()
        let directSession = try! #require(connected)

        #expect(directSession.vendor == .djiOsmo)
        #expect(directSession.gatewayHost == "192.168.2.1")
        #expect(directSession.localIPv4 == "192.168.2.3")
        #expect(directSession.joinPath == .manualSettings(detectedSSID: "OsmoPocket3-8821"))
        #expect(store.directSoftAP.temporaryJoinedSSID == nil)
        #expect(softAPTransport.bleReadCalls.isEmpty)
        #expect(softAPTransport.joinedHotspots.isEmpty)
        #expect(softAPTransport.openedDirectHosts == ["192.168.2.1"])

        // Let the direct session receive its initial stopped 02/80 telemetry frame.
        await Task.yield()
        await Task.yield()

        // Browse and pull .LRF proxy directly over 192.168.2.1 through MediaOffloadCoordinator!
        let clips = await store.mediaOffload.browseClips(for: directSession.id)
        #expect(clips.count == 1)
        #expect(offloadTransport.listedHosts == ["192.168.2.1"])

        let downloadedURL = await store.mediaOffload.downloadClip(clips[0], quality: .proxyLRF)
        #expect(downloadedURL != nil)
        #expect(offloadTransport.downloadHosts == ["192.168.2.1"])
        if let downloadedURL {
            try? FileManager.default.removeItem(at: downloadedURL.deletingLastPathComponent())
        }

        // Teardown for manual-join MUST NOT call removeTemporaryHotspot!
        await store.directSoftAP.disconnectDirectSoftAP()
        #expect(store.directSoftAP.state == .idle)
        #expect(store.activeDirectDJISession == nil)
        #expect(softAPTransport.removedHotspotSSIDs.isEmpty)
        #expect(store.kit.showNetworkSSID == "SHOW")
        #expect(try! secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == "ShowPass!")
    }

    @Test("Manual-join Insta360 Luna SoftAP resolves 192.168.42.1 and tears down without removing hotspot config")
    @MainActor
    func manualJoinInsta360LunaResolvesGateway() async {
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.localIPv4s = ["192.168.42.7"]
        softAPTransport.currentSSIDValue = "LunaUltra-1234"

        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: nil
        )
        let connected = await coordinator.connectManualSoftAP()
        let session = try! #require(connected)

        #expect(session.vendor == .insta360Luna)
        #expect(session.gatewayHost == "192.168.42.1")
        #expect(session.localIPv4 == "192.168.42.7")
        #expect(session.joinPath == .manualSettings(detectedSSID: "LunaUltra-1234"))
        #expect(coordinator.activeDJISession == nil)
        #expect(coordinator.temporaryJoinedSSID == nil)
        let probedLuna = softAPTransport.probedGateways.contains(where: { $0.host == "192.168.42.1" && $0.vendor == .insta360Luna })
        #expect(probedLuna)

        await coordinator.disconnectDirectSoftAP()
        #expect(coordinator.state == .idle)
        #expect(softAPTransport.removedHotspotSSIDs.isEmpty)
    }

    @Test("Manual-join fails cleanly with guidance when no SoftAP subnet or reachable gateway is detected")
    @MainActor
    func manualJoinFailsCleanlyWhenNoSoftAPPresent() async {
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.localIPv4s = ["192.168.8.175"]
        softAPTransport.reachableGateways = ["192.168.2.1": false, "192.168.42.1": false]

        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: nil
        )

        let autoResult = await coordinator.connectManualSoftAP(preferredVendor: nil)
        #expect(autoResult == nil)
        let hasSettingsHint = coordinator.state.failureMessage?.contains("192.168.2.1") == true
        #expect(hasSettingsHint)

        let explicitResult = await coordinator.connectManualSoftAP(preferredVendor: .djiOsmo)
        #expect(explicitResult == nil)
        let hasUnreachableHint = coordinator.state.failureMessage?.contains("192.168.2.1") == true
        #expect(hasUnreachableHint)
    }
}
