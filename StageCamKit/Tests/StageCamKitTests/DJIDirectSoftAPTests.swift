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
    var failOpenDatalink = false
    var commissionCalls = 0
    var restoreCalls = 0

    func localStationAddress() -> String? { localIP }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { !failOpenDatalink }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        if failOpenDatalink {
            throw DJIStationError.cameraNotFoundOnNetwork
        }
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
    var onBLERead: (@MainActor (@escaping @MainActor () -> Bool) async throws -> Void)?
    var hotspotJoinError: Error?
    var onHotspotJoin: (@MainActor (@escaping @MainActor @Sendable () -> Bool) async throws -> Void)?
    var joinedLocalIPToReturn: String? = "192.168.2.2"
    var appliedTemporaryConfigToReturn = true
    var localIPv4s: [String] = []
    var currentSSIDValue: String?
    var reachableGateways: [String: Bool] = [
        "192.168.2.1": true,
        "192.168.42.1": true,
    ]
    var openDatalinkError: Error?
    var onOpenDatalink: (@MainActor (String, Data?) async throws -> Void)?
    var simulatedRemoteIdentity: Data? = Data([0x00, 0x05, 0x4F, 0x73, 0x6D, 0x6F, 0x36])

    private(set) var bleReadCalls: [DJIDiscoveredCamera] = []
    private(set) var joinedHotspots: [(ssid: String, passphrase: String, wpa3: Bool)] = []
    private(set) var removedHotspotSSIDs: [String] = []
    private(set) var probedGateways: [(host: String, vendor: DirectSoftAPVendor)] = []
    private(set) var openedDirectHosts: [String] = []
    private(set) var receivedExpectedIdentities: [Data?] = []
    private(set) var openedHandles: [DirectSoftAPTestDatalink] = []
    private(set) var lastFrameHandler: (@MainActor (Duml.Frame) -> Void)?

    func readSoftAPCredentialsOverBLE(
        camera: DJIDiscoveredCamera,
        isEntryAllowed: @escaping @MainActor () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPCredentials {
        bleReadCalls.append(camera)
        progress("Reading SoftAP credentials over BLE…")
        if let onBLERead {
            try await onBLERead(isEntryAllowed)
        }
        if let bleReadError {
            throw bleReadError
        }
        return bleCredentialsToReturn
    }

    func joinTemporaryHotspot(
        ssid: String,
        passphrase: String,
        wpa3: Bool,
        isAllowedToContinue: @escaping @MainActor @Sendable () -> Bool,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> DirectSoftAPHotspotJoinOutcome {
        joinedHotspots.append((ssid: ssid, passphrase: passphrase, wpa3: wpa3))
        progress("Joining \(ssid)…")
        if let onHotspotJoin {
            try await onHotspotJoin(isAllowedToContinue)
        }
        if let hotspotJoinError {
            throw hotspotJoinError
        }
        if let joinedLocalIPToReturn {
            localIPv4s = [joinedLocalIPToReturn]
        }
        currentSSIDValue = ssid
        return DirectSoftAPHotspotJoinOutcome(
            localIPv4: joinedLocalIPToReturn,
            appliedTemporaryConfiguration: appliedTemporaryConfigToReturn
        )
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
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        openedDirectHosts.append(host)
        receivedExpectedIdentities.append(expectedIdentity)
        if let onOpenDatalink {
            try await onOpenDatalink(host, expectedIdentity)
        }
        if let openDatalinkError {
            throw openDatalinkError
        }
        if let expectedIdentity, !expectedIdentity.isEmpty,
           let simulatedRemoteIdentity, simulatedRemoteIdentity != expectedIdentity
        {
            throw DJIStationError.identityMismatch(host)
        }
        let handle = DirectSoftAPTestDatalink(host: host)
        openedHandles.append(handle)
        lastFrameHandler = onFrame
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
    var onListClips: (@MainActor (DJIStationSession) async throws -> [CameraMediaClip])?

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] {
        let host = session.connectedHost ?? ""
        lock.withLock { listedHosts.append(host) }
        if let onListClips {
            return try await onListClips(session)
        }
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

@MainActor
private final class HotspotFixture {
    var current: String?
    var configured: [String] = []
    var lookupFails = false
    var clearOnNextLookup = false
    var refusal: CameraHotspotJoinRefusal.Reason?
    var invalidateOnCompletion = false
    var valid = true
    var applies = 0
    var removed: [String] = []

    func makeOwner() -> DirectHotspotOwner {
        DirectHotspotOwner(
            native: CameraHotspotOperations(
                apply: { value in
                    self.applies += 1
                    if self.invalidateOnCompletion { self.valid = false }
                    if let refusal = self.refusal {
                        let response = CameraHotspotJoinRefusal(reason: refusal, network: "Camera")
                        throw NSError(domain: CameraHotspotJoinRefusal.platformErrorDomain, code: response.rawCode)
                    }
                },
                remove: { self.removed.append($0) }
            ),
            currentSSID: { self.current },
            configuredSSIDs: {
                if self.lookupFails { throw CameraHotspotError.timedOut }
                let result = self.configured
                if self.clearOnNextLookup {
                    self.current = nil
                    self.configured = []
                    self.clearOnNextLookup = false
                }
                return result
            }
        )
    }
}

@Suite("Direct Wi-Fi native configuration ownership")
@MainActor
struct DirectHotspotOwnerTests {
    private static let temporary = CameraHotspotConfiguration(
        selection: .ssid("Camera"), security: .personal(passphrase: "fixture-only"), joinOnce: true
    )

    @Test("Only a fresh temporary configuration can be removed, exactly once")
    func freshConfiguration() async throws {
        let system = HotspotFixture()
        system.configured = ["SHOW", "Osmo-Other"]
        let owner = system.makeOwner()
        try await owner.host.withAttempt({ true }) { operations in
            operations.remove("Osmo-Other")
            try await operations.apply(Self.temporary)
            operations.remove("SHOW")
        }
        #expect(owner.ownedSSID == "Camera")
        owner.host.remove("Osmo-Other", { true })
        owner.host.remove("Camera", { false })
        #expect(system.removed.isEmpty)
        owner.host.remove("Camera", { true })
        owner.host.remove("Camera", { true })
        #expect(system.removed == ["Camera"])
        #expect(owner.ownedSSID == nil)
    }

    @Test("A failed lookup or an existing saved profile prevents native replacement")
    func savedProfile() async {
        for lookupFails in [false, true] {
            let system = HotspotFixture()
            system.lookupFails = lookupFails
            system.configured = ["Camera"]
            let owner = system.makeOwner()
            do {
                try await owner.host.withAttempt({ true }) { try await $0.apply(Self.temporary) }
                Issue.record("Expected a refused join")
            } catch {
                if lookupFails {
                    #expect(error is CameraHotspotError)
                } else {
                    #expect(error.localizedDescription.contains("Connect Manual DJI SoftAP"))
                }
            }
            owner.host.remove("Camera", { true })
            #expect(system.applies == 0)
            #expect(system.removed.isEmpty)
        }
    }

    @Test("A reused network or native alreadyAssociated reply never transfers ownership")
    func existingAssociation() async throws {
        for alreadyCurrent in [false, true] {
            let system = HotspotFixture()
            system.current = alreadyCurrent ? "Camera" : nil
            system.refusal = .alreadyAssociated
            let owner = system.makeOwner()
            try await owner.host.withAttempt({ true }) { operations in
                try await operations.apply(Self.temporary)
                operations.remove("Camera")
            }
            #expect(system.applies == (alreadyCurrent ? 0 : 1))
            #expect(owner.ownedSSID == nil)
            owner.host.remove("Camera", { true })
            #expect(system.removed.isEmpty)
        }
    }

    @Test("A pending first request cannot authorize replacement of a newly visible profile")
    func pendingBeforeSuccess() async throws {
        for joined in [false, true] {
            let system = HotspotFixture()
            system.refusal = .pending
            let owner = system.makeOwner()
            do {
                try await owner.host.withAttempt({ true }) { operations in
                    do {
                        try await operations.apply(Self.temporary)
                        Issue.record("Expected a pending request")
                    } catch let refusal as CameraHotspotJoinRefusal {
                        #expect(refusal.reason == .pending)
                    }
                    operations.remove("Camera")
                    system.refusal = nil
                    system.current = joined ? "Camera" : nil
                    system.configured = ["Camera"]
                    try await operations.apply(Self.temporary)
                }
                #expect(joined)
            } catch DirectSoftAPError.hotspotJoinFailed(let detail) {
                #expect(!joined)
                #expect(detail.contains("Connect Manual DJI SoftAP"))
            }
            owner.host.remove("Camera", { true })
            #expect(system.applies == 1)
            #expect(system.removed.isEmpty)
            #expect(owner.ownedSSID == nil)
        }
    }

    @Test("Retry applies again even if iOS still reports the temporary configuration just removed")
    func retryBeforeLookupRefresh() async throws {
        let system = HotspotFixture()
        let owner = system.makeOwner()
        try await owner.host.withAttempt({ true }) { operations in
            try await operations.apply(Self.temporary)
            operations.remove("Camera")
            system.current = "Camera"
            system.configured = ["Camera"]
            system.refusal = .pending
            do {
                try await operations.apply(Self.temporary)
                Issue.record("Expected a retryable refusal")
            } catch let refusal as CameraHotspotJoinRefusal {
                #expect(refusal.retryMayJoin)
            }
            system.refusal = nil
            try await operations.apply(Self.temporary)
        }
        #expect(system.applies == 3)
        #expect(owner.ownedSSID == "Camera")
        owner.host.remove("Camera", { true })
        #expect(system.removed == ["Camera", "Camera"])
        // A new attempt waits for iOS to stop reporting the old profile.
        system.clearOnNextLookup = true
        try await owner.host.withAttempt({ true }) { operations in
            #expect(system.current == nil)
            try await operations.apply(Self.temporary)
        }
        #expect(system.applies == 4)
        #expect(owner.ownedSSID == "Camera")
        owner.host.remove("Camera", { true })
    }

    @Test("Already associated after a retry does not authorize a second removal")
    func retryAlreadyAssociated() async throws {
        let system = HotspotFixture()
        let owner = system.makeOwner()
        try await owner.host.withAttempt({ true }) { operations in
            try await operations.apply(Self.temporary)
            operations.remove("Camera")
            system.refusal = .alreadyAssociated
            try await operations.apply(Self.temporary)
        }
        owner.host.remove("Camera", { true })
        #expect(system.applies == 2)
        #expect(system.removed == ["Camera"])
        #expect(owner.ownedSSID == nil)
    }

    @Test("Retry consumes the previous success and a refused apply creates no ownership")
    func retryAfterSuccess() async {
        let system = HotspotFixture()
        let owner = system.makeOwner()
        do {
            try await owner.host.withAttempt({ true }) { operations in
                try await operations.apply(Self.temporary)
                operations.remove("Camera")
                system.refusal = .userDenied
                try await operations.apply(Self.temporary)
            }
            Issue.record("Expected the retry to fail")
        } catch {
            #expect((error as? CameraHotspotJoinRefusal)?.reason == .userDenied)
        }
        owner.host.remove("Camera", { true })
        #expect(system.applies == 2)
        #expect(system.removed == ["Camera"])
        #expect(owner.ownedSSID == nil)
    }

    @Test("Late native completion after entry invalidation cleans up only a successful apply")
    func cancelledDuringApply() async {
        for result: CameraHotspotJoinRefusal.Reason? in [nil, .alreadyAssociated, .userDenied] {
            let system = HotspotFixture()
            system.refusal = result
            system.invalidateOnCompletion = true
            let owner = system.makeOwner()
            do {
                try await owner.host.withAttempt({ system.valid }) { try await $0.apply(Self.temporary) }
                Issue.record("Expected cancellation")
            } catch {
                #expect(error is CancellationError)
            }
            #expect(system.removed == (result == nil ? ["Camera"] : []))
            #expect(owner.ownedSSID == nil)
        }
    }

    @Test("Task cancellation awaits the native callback and removes a late successful apply once")
    func taskCancellation() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        var callback: CheckedContinuation<Void, Never>?
        var removals: [String] = []
        let owner = DirectHotspotOwner(
            native: CameraHotspotOperations(
                apply: { _ in
                    await withCheckedContinuation {
                        callback = $0
                        signal.finish()
                    }
                },
                remove: { removals.append($0) }
            ),
            currentSSID: { nil },
            configuredSSIDs: { [] }
        )
        var completed = false
        let join = Task { @MainActor in
            defer {
                completed = true
                signal.finish()
            }
            try await owner.host.withAttempt({ true }) { try await $0.apply(Self.temporary) }
        }
        for await _ in started {}
        join.cancel()
        for _ in 0..<5 { await Task.yield() }
        #expect(!completed)
        #expect(removals.isEmpty)
        #expect(callback != nil)
        callback?.resume()
        do {
            try await join.value
            Issue.record("Expected task cancellation")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(removals == ["Camera"])
        #expect(owner.ownedSSID == nil)
    }

    @Test("Join failure after successful apply cleans up before a later no-apply attempt")
    func failedRoute() async throws {
        let system = HotspotFixture()
        let owner = system.makeOwner()
        do {
            try await owner.host.withAttempt({ true }) { operations in
                try await operations.apply(Self.temporary)
                throw CameraHotspotError.timedOut
            }
            Issue.record("Expected route lookup to fail")
        } catch CameraHotspotError.timedOut {}
        try await owner.host.withAttempt({ true }) { _ in }
        #expect(owner.ownedSSID == nil)
        #expect(system.removed == ["Camera"])
    }
}

@Suite("Direct Camera Wi-Fi (SoftAP) Mode")
struct DJIDirectSoftAPTests {

    // MARK: 1. Hard Active-Recording & Commissioning Guardrails

    @Test("Policy refuses entry for recording, connected-unknown, command-in-flight, group command, or commissioning")
    func policyEnforcesHardRecordingGuardrail() {
        let camA = UUID()
        let camB = UUID()

        let recordingBlock = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped),
            DirectSoftAPCameraSnapshot(cameraID: camB, nickname: "Close-up", isConnected: true, recording: .recording(elapsedSeconds: 42)),
        ])
        #expect(recordingBlock == .recordingInProgress(cameraNames: ["Close-up"]))

        let unknownBlock = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped),
            DirectSoftAPCameraSnapshot(cameraID: camB, nickname: "Nano", isConnected: true, recording: .unknown),
        ])
        #expect(unknownBlock == .recordingStateUnknown(cameraNames: ["Nano"]))

        let commandInFlightBlock = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped, isCommandInFlight: true),
        ])
        #expect(commandInFlightBlock == .commandInFlight(cameraNames: ["Wide"]))

        let groupBlock = DirectSoftAPPolicy.entryBlockReason(
            cameras: [DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped)],
            isGroupCommandInFlight: true
        )
        #expect(groupBlock == .groupCommandInFlight)

        let commissioningBlock = DirectSoftAPPolicy.entryBlockReason(
            cameras: [DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: true, recording: .stopped)],
            isCommissioningInProgress: true
        )
        #expect(commissioningBlock == .commissioningInProgress)

        // Offline/disconnected cameras with `.unknown` state do NOT block router-free bench mode.
        let allowed = DirectSoftAPPolicy.entryBlockReason(cameras: [
            DirectSoftAPCameraSnapshot(cameraID: camA, nickname: "Wide", isConnected: false, recording: .unknown),
            DirectSoftAPCameraSnapshot(cameraID: camB, nickname: "Close-up", isConnected: true, recording: .stopped),
        ])
        #expect(allowed == nil)
    }

    @Test("Coordinator strictly refuses BLE and Manual SoftAP entry when kit camera is recording or connected-unknown")
    @MainActor
    func coordinatorRefusesEntryWhenRecordingOrConnectedUnknown() async throws {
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
        let session = try #require(store.sessions[camID])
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

    @Test("Recording started during BLE read, hotspot join, or datalink setup aborts entry and cleans up")
    @MainActor
    func recordingMidFlightAbortsEntryAtEveryStage() async {
        let camID = UUID()
        var snapshots: [DirectSoftAPCameraSnapshot] = [
            DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .stopped)
        ]

        // Stage 1: recording begins during BLE credential read -> isEntryAllowed flips false & hotspot never applies.
        let transport1 = MockDirectSoftAPTransport()
        var allowedAfterStart = true
        transport1.onBLERead = { isEntryAllowed in
            #expect(isEntryAllowed())
            snapshots = [
                DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .recording(elapsedSeconds: 1))
            ]
            allowedAfterStart = isEntryAllowed()
        }
        let coord1 = DirectSoftAPCoordinator(
            transport: transport1,
            cameraSnapshotsProvider: { snapshots },
            logStore: nil
        )
        let cam = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        let res1 = await coord1.joinViaBLE(camera: cam)
        #expect(res1 == nil)
        #expect(!allowedAfterStart)
        #expect(transport1.joinedHotspots.isEmpty)
        #expect(coord1.temporaryJoinedSSID == nil)

        // Stage 2: recording cancels Auto-Join mid-hotspot-join via controlled continuation ->
        // entry aborts cleanly AND subsequent join succeeds after recording stops (no leaked activeEntryTask!).
        snapshots = [
            DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .stopped)
        ]
        let transportHotspot = MockDirectSoftAPTransport()
        var hotspotEnteredContinuation: CheckedContinuation<Void, Never>?
        var hotspotReleaseContinuation: CheckedContinuation<Void, Never>?
        var allowedDuringHotspot = true
        transportHotspot.onHotspotJoin = { isAllowed in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                hotspotReleaseContinuation = cont
                hotspotEnteredContinuation?.resume()
            }
            allowedDuringHotspot = isAllowed()
            if !allowedDuringHotspot {
                throw CancellationError()
            }
        }
        let coordHotspot = DirectSoftAPCoordinator(
            transport: transportHotspot,
            cameraSnapshotsProvider: { snapshots },
            logStore: nil
        )
        let enteredHotspot = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                hotspotEnteredContinuation = cont
            }
        }
        let joinTask = Task { @MainActor in
            await coordHotspot.joinViaBLE(camera: cam)
        }
        await enteredHotspot.value
        snapshots = [
            DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .recording(elapsedSeconds: 1))
        ]
        let cancelDrainTask = Task { @MainActor in
            await coordHotspot.cancelAndDrainPendingEntryForRecording()
        }
        hotspotReleaseContinuation?.resume()
        await cancelDrainTask.value
        let resHotspot = await joinTask.value
        #expect(resHotspot == nil)
        #expect(!allowedDuringHotspot)
        #expect(coordHotspot.activeDJISession == nil)

        // Verify a subsequent join succeeds once recording stops (activeEntryTask was cleanly cleared).
        snapshots = [
            DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .stopped)
        ]
        transportHotspot.onHotspotJoin = nil
        let recovered = await coordHotspot.joinViaBLE(camera: cam)
        #expect(recovered != nil)
        await coordHotspot.disconnectDirectSoftAP()

        // Stage 3: recording begins during datalink open AFTER temporary hotspot applied -> provisional session closed & hotspot removed.
        snapshots = [
            DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .stopped)
        ]
        let transport2 = MockDirectSoftAPTransport()
        transport2.onOpenDatalink = { _, _ in
            snapshots = [
                DirectSoftAPCameraSnapshot(cameraID: camID, nickname: "Stage Wide", isConnected: true, recording: .recording(elapsedSeconds: 2))
            ]
        }
        let coord2 = DirectSoftAPCoordinator(
            transport: transport2,
            cameraSnapshotsProvider: { snapshots },
            logStore: nil
        )
        let res2 = await coord2.joinViaBLE(camera: cam)
        #expect(res2 == nil)
        #expect(coord2.activeDJISession == nil)
        #expect(coord2.temporaryJoinedSSID == nil)
        #expect(transport2.openedHandles.first?.isClosed == true)
        #expect(transport2.removedHotspotSSIDs == ["OsmoAction6-4F2A"])
    }

    @Test("Recording on active Direct SoftAP camera blocks switching while preserving active .connected state")
    @MainActor
    func activeDirectRecordingBlocksSwitchingCameras() async throws {
        let softAPTransport = MockDirectSoftAPTransport()
        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: nil
        )
        let camA = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-A", modelName: "Osmo Action 6", modelId: 0x0018)
        let connected = try #require(await coordinator.joinViaBLE(camera: camA))
        #expect(connected.vendor == .djiOsmo)

        // Physical button starts recording on the connected Direct camera.
        softAPTransport.lastFrameHandler?(makeDirectStatusFrame(recording: true))
        #expect(coordinator.activeDJISession?.telemetry.recording.isConfirmedRecording == true)
        #expect(coordinator.isBlockedByRecording)

        let camB = DJIDiscoveredCamera(id: UUID(), name: "OsmoPocket3-B", modelName: "Osmo Pocket 3", modelId: 0x0014)
        let blockedSwitch = await coordinator.joinViaBLE(camera: camB)
        #expect(blockedSwitch == nil)
        // Original recording Direct session AND `.connected` state MUST remain intact!
        #expect(coordinator.state == .connected(connected))
        #expect(coordinator.isDirectModeActive)
        #expect(coordinator.lastRefusalMessage != nil)
        #expect(softAPTransport.bleReadCalls.count == 1)
        #expect(softAPTransport.openedHandles.first?.isClosed == false)
    }

    @Test("External Bluetooth gate ownership (e.g. saved camera BLE fallback) blocks Manual Direct entry")
    @MainActor
    func externalBluetoothGateOwnershipBlocksManualDirectEntry() async {
        let gate = BluetoothSerialGate()
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.localIPv4s = ["192.168.2.2"]
        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            bluetoothGate: gate,
            logStore: nil
        )

        var gateAcquiredContinuation: CheckedContinuation<Void, Never>?
        var gateReleaseContinuation: CheckedContinuation<Void, Never>?
        let acquired = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                gateAcquiredContinuation = cont
            }
        }
        let externalOwner = Task { @MainActor in
            try? await gate.withExclusiveAccess {
                gateAcquiredContinuation?.resume()
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    gateReleaseContinuation = cont
                }
            }
        }
        await acquired.value

        #expect(coordinator.entryBlockReason() == .commissioningInProgress)
        let manualResult = await coordinator.connectManualSoftAP(preferredVendor: .djiOsmo)
        #expect(manualResult == nil)
        #expect(softAPTransport.probedGateways.isEmpty)

        gateReleaseContinuation?.resume()
        await externalOwner.value
        #expect(coordinator.entryBlockReason() == nil)
    }

    // MARK: 2. BLE Auto-Join, Zero SHOW Credential Leakage & Clean Teardown

    @Test("BLE Auto-Join connects direct SoftAP, blocks SHOW commissioning, redacts passphrase, and tears down cleanly")
    @MainActor
    func bleAutoJoinFullLifecycleAndTeardown() async throws {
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
        let directSession = try #require(await store.directSoftAP.joinViaBLE(camera: discovered))

        #expect(directSession.vendor == .djiOsmo)
        #expect(directSession.gatewayHost == "192.168.2.1")
        #expect(directSession.localIPv4 == "192.168.2.2")
        #expect(directSession.cameraName == "Stage Action 6")
        #expect(directSession.matchedKitCameraID == savedCamID)
        #expect(directSession.joinPath == .bleAutoJoin(bleIdentifier: bleID, ssid: "OsmoAction6-4F2A", wpa3: false, appliedTemporaryHotspot: true))
        #expect(store.directSoftAP.temporaryJoinedSSID == "OsmoAction6-4F2A")
        #expect(store.directSoftAP.state == .connected(directSession))
        #expect(store.activeDirectDJISession?.connectedHost == "192.168.2.1")

        // Verify expectedIdentity from BLE 07/07 was forwarded to direct datalink open!
        #expect(softAPTransport.receivedExpectedIdentities.first == softAPTransport.bleCredentialsToReturn.stationIdentity)

        // Hard invariant: while Direct SoftAP is active, neither Add Camera commissioning NOR
        // offline saved-camera BLE fallback may push SHOW credentials!
        let addOutcome = await store.addCameraByCommissioning(discovered, nickname: "Other", role: "Wide")
        #expect(addOutcome == nil)
        #expect(stationTransport.commissionCalls == 0)

        stationTransport.failOpenDatalink = true
        let savedSession = try #require(store.sessions[savedCamID])
        await savedSession.connect(explicitHost: "192.168.8.120", allowBLEFallback: true)
        #expect(stationTransport.commissionCalls == 0)

        // Verify zero SHOW credential leakage or mutation.
        #expect(store.kit == initialKitSnapshot)
        #expect(kitStore.saveCount == initialSaveCount)
        #expect(secretStore.writeCount == 0)
        #expect(secretStore.deleteCount == 0)
        #expect(try secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == "OriginalShowSecret!")
        #expect(softAPTransport.joinedHotspots.count == 1)
        #expect(softAPTransport.openedDirectHosts == ["192.168.2.1"])

        // Verify live preview & media offload visibility without polluting saved kit roster.
        #expect(store.orderedSessions.count == 1)
        #expect(store.mediaOffloadSessions.count == 2)
        #expect(store.mediaOffloadSessions.first?.cameraID == directSession.id)
        #expect(store.previewSession(for: directSession.id) != nil)

        // Clean teardown: removes temporary hotspot configuration and NEVER sends stop-record.
        let directHandle = try #require(softAPTransport.openedHandles.first)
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
        #expect(try secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == "OriginalShowSecret!")
    }

    @Test("BLE Auto-Join does not remove user-managed hotspot config when already joined to camera SoftAP")
    @MainActor
    func bleAutoJoinRespectsExistingUserWiFiOwnership() async throws {
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.appliedTemporaryConfigToReturn = false

        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: nil
        )
        let cam = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        let session = try #require(await coordinator.joinViaBLE(camera: cam))

        #expect(session.joinPath.temporaryHotspotSSID == nil)
        #expect(coordinator.temporaryJoinedSSID == nil)

        await coordinator.disconnectDirectSoftAP()
        #expect(coordinator.state == .idle)
        #expect(softAPTransport.removedHotspotSSIDs.isEmpty)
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
        logStore.flush()

        let logContents = (try? String(contentsOf: tempLogURL, encoding: .utf8)) ?? ""
        #expect(!logContents.isEmpty)
        #expect(!logContents.contains("SuperSecretSoftAPPass99"))
        #expect(logContents.contains("OsmoAction6-4F2A"))
    }

    @Test("BLE Auto-Join removes temporary hotspot configuration if direct datalink fails or identity mismatches")
    @MainActor
    func bleAutoJoinCleansUpTemporaryHotspotOnDatalinkOrIdentityFailure() async {
        let softAPTransport = MockDirectSoftAPTransport()
        // Simulate another Osmo body answering at 192.168.2.1 with a mismatched 07/07 identity.
        softAPTransport.simulatedRemoteIdentity = Data([0x00, 0x05, 0x4F, 0x74, 0x68, 0x65, 0x72])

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

    @Test("Permanent link loss tears down Direct mode and removes temporary hotspot configuration")
    @MainActor
    func permanentLinkLossCleansUpDirectMode() async throws {
        let softAPTransport = MockDirectSoftAPTransport()
        var fastTiming = DJIStationSession.TimingPolicy()
        fastTiming.reconnectDelays = [.milliseconds(1)]

        var disconnectedIDs: [UUID?] = []
        var disconnectDoneContinuation: CheckedContinuation<Void, Never>?
        let disconnectCompleted = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                disconnectDoneContinuation = cont
            }
        }
        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            onDisconnected: { id in
                disconnectedIDs.append(id)
                disconnectDoneContinuation?.resume()
                disconnectDoneContinuation = nil
            },
            timing: fastTiming,
            logStore: nil
        )
        let cam = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        let session = try #require(await coordinator.joinViaBLE(camera: cam))
        let activeSession = try #require(coordinator.activeDJISession)

        // Simulate powered-off camera: reconnect fails and exhausts its attempts deterministically.
        softAPTransport.openDatalinkError = DirectSoftAPError.datalinkFailed("unreachable")
        activeSession.scheduleReconnect(reason: "camera powered off")
        await disconnectCompleted.value

        #expect(!coordinator.isDirectModeActive)
        #expect(coordinator.activeDJISession == nil)
        #expect(coordinator.temporaryJoinedSSID == nil)
        #expect(softAPTransport.removedHotspotSSIDs == ["OsmoAction6-4F2A"])
        #expect(disconnectedIDs.contains(session.id))
        let hasLinkLostMsg = coordinator.state.failureMessage?.contains("link lost") == true
        #expect(hasLinkLostMsg)
    }

    // MARK: 3. Manual-Join Fallback Route Resolution & Media Offload Integration

    @Test("Route resolver maps DJI 192.168.2.x and Luna 192.168.42.x, isolates explicit vendor, and rejects non-SoftAP IPs")
    func routeResolverDetectsSoftAPSubnets() {
        let djiRoute = DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.8.175", "192.168.2.4"])
        #expect(djiRoute == DirectSoftAPRoute(vendor: .djiOsmo, gatewayHost: "192.168.2.1", localIPv4: "192.168.2.4"))

        let lunaRoute = DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.42.10"])
        #expect(lunaRoute == DirectSoftAPRoute(vendor: .insta360Luna, gatewayHost: "192.168.42.1", localIPv4: "192.168.42.10"))

        // Explicit vendor selection MUST NEVER fall back to the other vendor's subnet!
        #expect(DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.2.4"], preferredVendor: .insta360Luna) == nil)
        #expect(DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.42.10"], preferredVendor: .djiOsmo) == nil)
        let explicitLunaOnDJI = DirectSoftAPRouteResolver.resolveManualRoute(localIPv4s: ["192.168.2.4"], preferredVendor: .insta360Luna)
        #expect(explicitLunaOnDJI == DirectSoftAPRoute(vendor: .insta360Luna, gatewayHost: "192.168.42.1", localIPv4: nil))

        // Rejects gateway .1, network .0, broadcast .255, leading zeros, and SHOW router subnets.
        #expect(DirectSoftAPRouteResolver.detectRoute(localIPv4s: ["192.168.2.1", "192.168.2.0", "192.168.2.255", "192.168.42.01", "192.168.8.175"]) == nil)
    }

    @Test("Manual-join DJI SoftAP (192.168.2.1) feeds MediaOffloadCoordinator, preserves completed downloads on disconnect, and never removes user Wi-Fi")
    @MainActor
    func manualJoinDJIFeedsMediaOffloadAndKeepsCompletedDownloadsAccessible() async throws {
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

        let directSession = try #require(await store.directSoftAP.connectManualSoftAP())
        #expect(directSession.vendor == .djiOsmo)
        #expect(directSession.gatewayHost == "192.168.2.1")
        #expect(directSession.localIPv4 == "192.168.2.3")
        #expect(directSession.joinPath == .manualSettings(detectedSSID: "OsmoPocket3-8821"))
        #expect(store.directSoftAP.temporaryJoinedSSID == nil)
        #expect(softAPTransport.bleReadCalls.isEmpty)
        #expect(softAPTransport.joinedHotspots.isEmpty)
        #expect(softAPTransport.openedDirectHosts == ["192.168.2.1"])

        // Deterministically deliver confirmed STOPPED telemetry on @MainActor (no timing yield).
        softAPTransport.lastFrameHandler?(makeDirectStatusFrame(recording: false))
        #expect(store.activeDirectDJISession?.telemetry.recording.isConfirmedStopped == true)

        // Browse and pull .LRF proxy directly over 192.168.2.1 through MediaOffloadCoordinator!
        let clips = await store.mediaOffload.browseClips(for: directSession.id)
        let firstClip = try #require(clips.first)
        #expect(clips.count == 1)
        #expect(offloadTransport.listedHosts == ["192.168.2.1"])

        let downloadedURL = try #require(await store.mediaOffload.downloadClip(firstClip, quality: .proxyLRF))
        defer { try? FileManager.default.removeItem(at: downloadedURL.deletingLastPathComponent()) }
        #expect(offloadTransport.downloadHosts == ["192.168.2.1"])

        // Teardown for manual-join MUST NOT call removeTemporaryHotspot, cleans stale manifests,
        // and keeps the completed local file accessible for export!
        await store.directSoftAP.disconnectDirectSoftAP()
        #expect(store.directSoftAP.state == .idle)
        #expect(store.activeDirectDJISession == nil)
        #expect(softAPTransport.removedHotspotSSIDs.isEmpty)
        #expect(store.mediaOffload.clipsByCameraID[directSession.id] == nil)
        let orphanedCompleted = store.mediaOffload.completedTransfersNotIn(cameraIDs: Set(store.mediaOffloadSessions.map(\.cameraID)))
        #expect(orphanedCompleted.count == 1)
        #expect(orphanedCompleted.first?.status.completedFileURL == downloadedURL)
        #expect(store.hasCompletedMediaDownloads)
        #expect(store.kit.showNetworkSSID == "SHOW")
        #expect(try secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == "ShowPass!")
    }

    @Test("Disconnect drains real in-flight MediaOffloadCoordinator browse cleanup before closing Direct datalink")
    @MainActor
    func disconnectDrainsBrowseBeforeClosingDatalink() async throws {
        let kitStore = DirectSoftAPInMemoryKitStore(ShowKit(showNetworkSSID: "SHOW"))
        let secretStore = DirectSoftAPInMemorySecretStore()
        let stationTransport = DirectSoftAPMockStationTransport()
        let softAPTransport = MockDirectSoftAPTransport()
        let offloadTransport = DirectSoftAPMockOffloadTransport()

        var browseEnteredContinuation: CheckedContinuation<Void, Never>?
        var browseReleaseContinuation: CheckedContinuation<Void, Never>?
        var datalinkOpenDuringBrowseCleanup = false

        offloadTransport.onListClips = { _ in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                browseReleaseContinuation = cont
                browseEnteredContinuation?.resume()
            }
            // Simulate playback-exit frame cleanup running after cancellation before listClips returns.
            datalinkOpenDuringBrowseCleanup = (softAPTransport.openedHandles.first?.isClosed == false)
            throw CancellationError()
        }

        let store = StageControllerStore(
            transport: stationTransport,
            persistence: kitStore,
            secrets: secretStore,
            mediaOffloadTransport: offloadTransport,
            directSoftAPTransport: softAPTransport
        )
        let cam = DJIDiscoveredCamera(id: UUID(), name: "OsmoAction6-4F2A", modelName: "Osmo Action 6", modelId: 0x0018)
        let directSession = try #require(await store.directSoftAP.joinViaBLE(camera: cam))
        softAPTransport.lastFrameHandler?(makeDirectStatusFrame(recording: false))

        let entered = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                browseEnteredContinuation = cont
            }
        }
        let browseTask = Task { @MainActor in
            await store.mediaOffload.browseClips(for: directSession.id)
        }
        await entered.value

        // Even if recording cancel fired first, disconnectDirectSoftAP MUST still drain browse cleanup
        // BEFORE closing the datalink!
        store.mediaOffload.cancelActiveTransfersForRecording()
        let disconnectTask = Task { @MainActor in
            await store.directSoftAP.disconnectDirectSoftAP()
        }
        // Datalink must still be open while browse cleanup has not yet returned.
        await Task.yield()
        #expect(softAPTransport.openedHandles.first?.isClosed == false)

        browseReleaseContinuation?.resume()
        _ = await browseTask.value
        await disconnectTask.value

        #expect(datalinkOpenDuringBrowseCleanup)
        #expect(softAPTransport.openedHandles.first?.isClosed == true)
    }

    @Test("MediaOffloadCoordinator respects iPhone/multi-vendor recording safety snapshots")
    @MainActor
    func mediaOffloadRespectsIPhoneRecordingState() {
        let phoneID = UUID()
        let offload = MediaOffloadCoordinator(
            transport: DirectSoftAPMockOffloadTransport(),
            sessionsProvider: { [] },
            recordingSafetySnapshotsProvider: {
                [
                    DirectSoftAPCameraSnapshot(
                        cameraID: phoneID,
                        nickname: "Stage iPhone",
                        isConnected: true,
                        recording: .recording(elapsedSeconds: 12)
                    )
                ]
            },
            logStore: nil
        )
        #expect(offload.recordingBlockReason() == .recordingInProgress(cameraNames: ["Stage iPhone"]))
    }

    @Test("Manual-join Insta360 Luna SoftAP resolves 192.168.42.1 and tears down without removing hotspot config")
    @MainActor
    func manualJoinInsta360LunaResolvesGateway() async throws {
        let softAPTransport = MockDirectSoftAPTransport()
        softAPTransport.localIPv4s = ["192.168.42.7"]
        softAPTransport.currentSSIDValue = "LunaUltra-1234"

        let coordinator = DirectSoftAPCoordinator(
            transport: softAPTransport,
            cameraSnapshotsProvider: { [] },
            logStore: nil
        )
        let session = try #require(await coordinator.connectManualSoftAP())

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
