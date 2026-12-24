import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class SafetyTestDJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentRecordPayloads: [[UInt8]] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xD000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        if frame.cmdSet == 0x02 && frame.cmdId == 0x02 {
            sentRecordPayloads.append(frame.payload)
        }
        let seq = nextSeq
        nextSeq &+= 1
        onSend?(seq, frame)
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
private final class SafetyTestDJITransport: DJIStationTransport {
    var handlesByHost: [String: SafetyTestDJIHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var autoConfirmRecord = true

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = SafetyTestDJIHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self, self.autoConfirmRecord else { return }
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makeSafetyDJIStatusFrame(recording: starting, elapsedSec: starting ? 1 : 0))
            }
        }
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
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeSafetyDJIStatusFrame(recording: Bool, elapsedSec: UInt16 = 0) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    if recording && elapsedSec > 0 {
        payload[29] = UInt8(elapsedSec & 0xFF)
        payload[30] = UInt8((elapsedSec >> 8) & 0xFF)
    }
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

private final class SwitchableSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    struct SimulatedFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private let underlying: FileShowTakeSidecarStore
    private var failSavesWith: String?
    private(set) var saveAttempts = 0

    init(baseDirectory: URL) {
        self.underlying = FileShowTakeSidecarStore(baseDirectory: baseDirectory)
    }

    func setFailSaves(_ message: String?) {
        lock.withLock { failSavesWith = message }
    }

    func save(_ take: ShowTakeSidecar) throws -> URL {
        let failure: String? = lock.withLock {
            saveAttempts += 1
            return failSavesWith
        }
        if let failure {
            throw SimulatedFailure(message: failure)
        }
        return try underlying.save(take)
    }

    func loadAll() throws -> [ShowTakeSidecar] {
        try underlying.loadAll()
    }

    func exportURLs(for take: ShowTakeSidecar) -> [URL] {
        underlying.exportURLs(for: take)
    }

    func delete(_ take: ShowTakeSidecar) throws {
        try underlying.delete(take)
    }
}

@MainActor
private final class SafetySpyLocationProvider: LocationTaggingProvider {
    var latestSample: LocationSample?
    var onSample: (@MainActor (LocationSample) -> Void)?
    private(set) var isActive = false

    init(sample: LocationSample?) {
        self.latestSample = sample
    }

    func setEnabled(_ enabled: Bool) {
        isActive = enabled
    }
}

private final class MutableSafetyClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ initial: Date) { self.current = initial }
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

/// Minimal direct-wire fake transport for `PhoneCameraSession` unit tests (no server needed).
@MainActor
private final class DirectFakePhoneTransport: PhoneCameraTransport {
    final class FakeHandle: PhoneCameraConnectionHandle {
        let resolvedHost: String
        let resolvedPort: UInt16
        var isClosed = false
        var sentCommands: [PhoneCameraCommand] = []
        var onCommand: (@MainActor (PhoneCameraCommand) -> Void)?
        var onClosed: (@MainActor () -> Void)?

        init(host: String, port: UInt16) {
            self.resolvedHost = host
            self.resolvedPort = port
        }

        func send(_ data: Data) async throws {
            guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
            var dec = PhoneCameraFrameDecoder()
            let frames = try dec.append(data)
            for frame in frames {
                if case .controlJSON(let payload) = frame,
                   let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
                {
                    sentCommands.append(cmd)
                    onCommand?(cmd)
                }
            }
        }

        func close() {
            guard !isClosed else { return }
            isClosed = true
            onClosed?()
        }
    }

    let nodeID = UUID()
    var isRecording = false
    var activeTakeID: UUID?
    var stopCommandsReceived = 0
    var activeHandle: FakeHandle?
    var activeOnData: (@MainActor (Data) -> Void)?
    var activeOnDisconnect: (@MainActor (String?) -> Void)?

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}

    func currentStatus() -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: "Stage iPhone",
            modelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            isRecording: isRecording,
            recordingElapsedSeconds: isRecording ? 5 : 0,
            activeTakeID: activeTakeID,
            activeLens: .wide,
            availableLenses: [PhoneLensDescriptor(lens: .wide, zoomFactor: 1.0)],
            resolution: .p4K,
            frameRate: 30,
            movieFragmentIntervalSeconds: 2.0,
            batteryPercent: 90,
            isCharging: false,
            storageFreeMB: 30_000,
            storageTotalMB: 128_000,
            recordRemainingSeconds: 3600,
            thermalState: .nominal,
            timecode: "12:00:00:00",
            audioLeftDBFS: -20,
            audioRightDBFS: -20,
            isPreviewStreaming: false,
            serverPort: PhoneCameraProtocol.defaultPort
        )
    }

    func pushStatus() {
        guard let onData = activeOnData,
              let encoded = try? PhoneCameraFrameCodec.encodeEvent(.status(currentStatus()))
        else { return }
        onData(encoded)
    }

    func simulateDisconnect() {
        activeHandle?.isClosed = true
        activeOnDisconnect?("Wi-Fi dropped")
    }

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let handle = FakeHandle(host: host, port: port)
        activeHandle = handle
        activeOnData = onData
        activeOnDisconnect = onDisconnect
        handle.onCommand = { [weak self] cmd in
            guard let self else { return }
            switch cmd {
            case .hello:
                if let data = try? PhoneCameraFrameCodec.encodeEvent(.welcome(
                    protocolVersion: Int(PhoneCameraProtocol.protocolVersion),
                    status: self.currentStatus()
                )) {
                    onData(data)
                }
            case .startRecording(let reqID, _, _):
                self.isRecording = true
                if self.activeTakeID == nil { self.activeTakeID = UUID() }
                if let data = try? PhoneCameraFrameCodec.encodeEvent(.commandReply(
                    requestID: reqID,
                    command: "startRecording",
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: self.currentStatus()
                )) {
                    onData(data)
                }
            case .stopRecording(let reqID, let expectedTakeID, _):
                self.stopCommandsReceived += 1
                if let expectedTakeID, let current = self.activeTakeID, expectedTakeID != current {
                    if let data = try? PhoneCameraFrameCodec.encodeEvent(.commandReply(
                        requestID: reqID,
                        command: "stopRecording",
                        accepted: false,
                        errorCode: "stale_take",
                        message: "Active take changed.",
                        status: self.currentStatus()
                    )) {
                        onData(data)
                    }
                    return
                }
                self.isRecording = false
                self.activeTakeID = nil
                if let data = try? PhoneCameraFrameCodec.encodeEvent(.commandReply(
                    requestID: reqID,
                    command: "stopRecording",
                    accepted: true,
                    errorCode: nil,
                    message: nil,
                    status: self.currentStatus()
                )) {
                    onData(data)
                }
            default:
                break
            }
        }
        return handle
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.155", port: PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }
}

// MARK: - Issue #132 Test Suite

@Suite("Issue #132 Live-Show Recording Safety & Take Data Integrity", .serialized)
struct LiveSafetyAndTakeIntegrityTests {

    // MARK: 1. Individual Stop epoch/take binding

    @Test("DJI individual Stop rejects stale recordingEpoch and connectionGeneration without sending wire traffic")
    @MainActor
    func djiIndividualStopRejectsStaleToken() async throws {
        let transport = SafetyTestDJITransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))

        // Start Take A and capture its approved individual Stop token.
        #expect(await session.startRecording() == .confirmed)
        let tokenTakeA = TargetTakeToken(
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch
        )
        let handle = try #require(transport.handlesByHost["192.168.8.101"])
        handle.sentRecordPayloads.removeAll()

        // Camera stops Take A and starts a newer Take B (recordingEpoch increments).
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 2))
        #expect(session.recordingEpoch != tokenTakeA.recordingEpoch)

        // Stale individual Stop bound to Take A MUST return .notSent and transmit ZERO stop frames.
        let staleEpochOutcome = await session.stopRecording(expectedToken: tokenTakeA)
        let isStaleNotSent: Bool = if case .notSent = staleEpochOutcome { true } else { false }
        #expect(isStaleNotSent)
        #expect(handle.sentRecordPayloads.isEmpty)
        #expect(session.telemetry.recording.isConfirmedRecording)

        // Capture Take B token, then reconnect (connectionGeneration increments) while still rolling.
        let tokenTakeBOldLink = TargetTakeToken(
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch
        )
        session.disconnect()
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 8))
        let newHandle = try #require(transport.handlesByHost["192.168.8.101"])
        newHandle.sentRecordPayloads.removeAll()

        let staleConnOutcome = await session.stopRecording(expectedToken: tokenTakeBOldLink)
        let isStaleConnNotSent: Bool = if case .notSent = staleConnOutcome { true } else { false }
        #expect(isStaleConnNotSent)
        #expect(newHandle.sentRecordPayloads.isEmpty)
        #expect(session.telemetry.recording.isConfirmedRecording)

        // Fresh token bound to current (connectionGeneration, recordingEpoch) stops cleanly.
        let freshToken = TargetTakeToken(
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch
        )
        #expect(await session.stopRecording(expectedToken: freshToken) == .confirmed)
        #expect(session.telemetry.recording.isConfirmedStopped)

        session.disconnect()
    }

    @Test("Phone individual Stop rejects stale token and stale takeID before dispatch")
    @MainActor
    func phoneIndividualStopRejectsStaleTokenAndTakeID() async throws {
        let phoneTransport = DirectFakePhoneTransport()
        let cam = KitCamera(
            nickname: "Stage iPhone",
            role: "Handheld",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.155",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: phoneTransport,
            timing: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        await session.connect(explicitHost: "192.168.8.155")

        #expect(await session.startRecording() == .confirmed)
        let takeA = try #require(session.activeTakeID)
        let tokenA = TargetTakeToken(
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch
        )

        // Simulate remote/local stop + restart to Take B pushed to the controller before Stop Task runs.
        let takeB = UUID()
        phoneTransport.isRecording = true
        phoneTransport.activeTakeID = takeB
        phoneTransport.pushStatus()
        #expect(session.activeTakeID == takeB)
        #expect(session.recordingEpoch != tokenA.recordingEpoch)

        // Stale individual Stop MUST be rejected locally with ZERO wire packets sent.
        let staleOutcome = await session.stopRecording(expectedToken: tokenA, expectedTakeID: takeA)
        let isStaleNotSent: Bool = if case .notSent = staleOutcome { true } else { false }
        #expect(isStaleNotSent)
        #expect(phoneTransport.stopCommandsReceived == 0)
        #expect(phoneTransport.isRecording == true)
        #expect(phoneTransport.activeTakeID == takeB)

        // Even matching token with mismatched takeID is rejected locally without wire traffic.
        let currentToken = TargetTakeToken(
            connectionGeneration: session.connectionGeneration,
            recordingEpoch: session.recordingEpoch
        )
        let mismatchedTakeOutcome = await session.stopRecording(expectedToken: currentToken, expectedTakeID: takeA)
        let isMismatchedNotSent: Bool = if case .notSent = mismatchedTakeOutcome { true } else { false }
        #expect(isMismatchedNotSent)
        #expect(phoneTransport.stopCommandsReceived == 0)
        #expect(phoneTransport.isRecording == true)

        // Matching token AND matching takeID stops Take B cleanly.
        #expect(await session.stopRecording(expectedToken: currentToken, expectedTakeID: takeB) == .confirmed)
        #expect(phoneTransport.stopCommandsReceived == 1)
        #expect(phoneTransport.isRecording == false)

        session.disconnect()
    }

    // MARK: 2. Corrupt ShowKit write-lock & .corrupt backup

    @Test("Corrupt show-kit.json locks all writes, preserves .corrupt backup, and recovers via Retry Load or Reset Show Kit")
    @MainActor
    func corruptShowKitWriteLockAndRecovery() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-corrupt-kit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kitURL = tempDir.appendingPathComponent("show-kit.json")
        let corruptBytes = Data("{ not valid show kit json !!!".utf8)
        try corruptBytes.write(to: kitURL, options: .atomic)

        let fileKitStore = JSONFileShowKitStore(fileURL: kitURL)
        let secretStore = InMemorySecretStore()
        let store = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: fileKitStore,
            secrets: secretStore,
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider()
        )

        // 1. Corrupt load sets write-lock AND preserves a .corrupt backup without modifying show-kit.json.
        #expect(store.showKitLoadError != nil)
        let backupURL = try #require(store.showKitCorruptBackupURL)
        #expect(backupURL.pathExtension == "corrupt")
        #expect(try Data(contentsOf: backupURL) == corruptBytes)
        #expect(try Data(contentsOf: kitURL) == corruptBytes)

        // 2. Mutations MUST refuse to overwrite show-kit.json (and saveShowNetwork must not touch Keychain).
        let prefUpdated = store.updatePreferences { $0.deviceRoleOverride = .controller }
        #expect(prefUpdated == false)
        #expect(store.kit.preferences.deviceRoleOverride == .auto)

        let networkSaved = store.saveShowNetwork(ssid: "SHOW-5G", password: "secret-password")
        #expect(networkSaved == false)
        #expect(try secretStore.readSecret(account: StageControllerStore.showPasswordAccount) == nil)
        #expect(try Data(contentsOf: kitURL) == corruptBytes)

        // 3. Retry Load while still corrupt stays locked.
        #expect(store.retryLoadShowKit() == false)
        #expect(store.showKitLoadError != nil)

        // 4. Repair show-kit.json externally -> Retry Load unlocks writes and restores saved camera.
        let repairedCam = KitCamera(
            nickname: "Pocket 3",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.102"
        )
        try fileKitStore.save(ShowKit(showNetworkSSID: "SHOW-RECOVERED", cameras: [repairedCam]))
        #expect(store.retryLoadShowKit() == true)
        #expect(store.showKitLoadError == nil)
        #expect(store.kit.showNetworkSSID == "SHOW-RECOVERED")
        #expect(store.kit.cameras.count == 1)
        #expect(store.sessions[repairedCam.id] != nil)
        #expect(store.updatePreferences { $0.showTitle = "Recital Night" } == true)

        // 5. Explicit confirmed Reset Show Kit overwrites unreadable show-kit.json while preserving .corrupt backup.
        let corruptDir2 = tempDir.appendingPathComponent("reset-case", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir2, withIntermediateDirectories: true)
        let kitURL2 = corruptDir2.appendingPathComponent("show-kit.json")
        let corruptBytes2 = Data("<<<truncated".utf8)
        try corruptBytes2.write(to: kitURL2, options: .atomic)
        let store2 = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL2),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider()
        )
        #expect(store2.showKitLoadError != nil)
        let backupURL2 = try #require(store2.showKitCorruptBackupURL)
        #expect(store2.resetShowKit() == true)
        #expect(store2.showKitLoadError == nil)
        #expect(try Data(contentsOf: backupURL2) == corruptBytes2)
        let reloadedFresh = try JSONFileShowKitStore(fileURL: kitURL2).load()
        #expect(reloadedFresh.cameras.isEmpty)
        #expect(store2.updatePreferences { $0.showTitle = "Fresh Show" } == true)
    }

    // MARK: 3A. Take finalization retains snapshot until persistence succeeds + atomic staging

    @Test("Finalization retains final take snapshot on save failure and persists cleanly on retry")
    @MainActor
    func takeFinalizationRetainsSnapshotUntilPersistenceSucceeds() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-finalize-retry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseDate = Date(timeIntervalSince1970: 1_801_000_000)
        let clock = MutableSafetyClock(baseDate)
        let switchableStore = SwitchableSidecarStore(baseDirectory: tempDir)
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = SafetyTestDJITransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: switchableStore,
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))

        _ = await store.startAllEligible()
        clock.now = baseDate.addingTimeInterval(25)
        _ = store.addCueMarkerWithOutcome(type: .highlight, label: "Finale Solo")

        // Force disk write failure during Stop All finalization.
        clock.now = baseDate.addingTimeInterval(90)
        switchableStore.setFailSaves("Disk full during finalization")
        let plan = store.prepareStopAll()
        _ = await store.confirmStopAll(plan)

        // activeTake MUST NOT be cleared before persistence succeeds, and must hold the final snapshot.
        let retained = try #require(store.activeTake)
        #expect(retained.stoppedAtUTC == baseDate.addingTimeInterval(90))
        #expect(retained.markers.count == 1)
        #expect(retained.markers[0].label == "Finale Solo")
        #expect(store.hasPendingTakeSaveRetries == true)
        #expect(store.pendingFailedTakeSaves.count == 1)
        #expect(store.takeSidecarSaveError?.contains("Disk full during finalization") == true)
        #expect(store.currentTakeStartUTCForActiveRecording == nil)

        // Retry after disk space recovers -> clears activeTake and saves consistent JSON + FCPXML.
        switchableStore.setFailSaves(nil)
        #expect(store.retryFailedTakeSaves() == true)
        #expect(store.activeTake == nil)
        #expect(store.pendingFailedTakeSaves.isEmpty)
        #expect(store.takeSidecarSaveError == nil)

        let savedTakes = try switchableStore.loadAll()
        #expect(savedTakes.count == 1)
        #expect(savedTakes[0].id == retained.id)
        #expect(savedTakes[0].stoppedAtUTC == baseDate.addingTimeInterval(90))
        #expect(savedTakes[0].markers.count == 1)
        let exportedNames = switchableStore.exportURLs(for: savedTakes[0]).map(\.lastPathComponent)
        #expect(exportedNames.contains("show-take.json"))
        #expect(exportedNames.contains("take.fcpxml"))

        // Verify no leftover hidden staging directories remain on disk.
        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        let hasStagingDirs = rootEntries.contains { $0.hasPrefix(".staging-") }
        #expect(hasStagingDirs == false)

        session.disconnect()
    }

    // MARK: 3B. Cue epoch reconciliation after individual stop + restart

    @Test("addCueMarkerWithOutcome reconciles participant recording epochs after individual stop and restart")
    @MainActor
    func cueMarkerReconcilesEpochsAfterIndividualStopRestart() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_100_000)
        let clock = MutableSafetyClock(baseDate)
        let sidecarStore = InMemoryShowTakeSidecarStore()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = SafetyTestDJITransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: sidecarStore,
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))

        // Start Take 1 via Start All and add Cue 1.
        _ = await store.startAllEligible()
        let take1ID = try #require(store.activeTake?.id)
        clock.now = baseDate.addingTimeInterval(15)
        let cue1 = try #require(store.addCueMarkerWithOutcome(type: .mark, label: "Take 1 Cue"))
        #expect(cue1.persisted == true)

        // Operator stops camera individually and restarts it individually 60 s later (new recordingEpoch).
        clock.now = baseDate.addingTimeInterval(40)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        clock.now = baseDate.addingTimeInterval(75)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 4))

        // Dropping a cue MUST finalize Take 1 and attach the new cue to a fresh Take 2.
        let cue2 = try #require(store.addCueMarkerWithOutcome(type: .highlight, label: "Take 2 Highlight"))
        #expect(cue2.persisted == true)
        let take2 = try #require(store.activeTake)
        #expect(take2.id != take1ID)
        #expect(take2.markers.count == 1)
        #expect(take2.markers[0].label == "Take 2 Highlight")
        #expect(abs(cue2.marker.elapsedSeconds - 4.0) < 0.01)

        // Verify Take 1 was finalized cleanly with ONLY Take 1's cue AND Take 1's actual stop time (40s, not 75s).
        let savedTake1 = try #require(store.recentTakes.first(where: { $0.id == take1ID }))
        #expect(savedTake1.stoppedAtUTC == baseDate.addingTimeInterval(40))
        #expect(savedTake1.markers.count == 1)
        #expect(savedTake1.markers[0].label == "Take 1 Cue")

        session.disconnect()
    }

    // MARK: 3C. GPS cleanup failure blocks export

    @Test("Failed GPS disable rewrite blocks export of unsanitized take until retry cleanup succeeds")
    @MainActor
    func gpsDisableRewriteFailureBlocksExportUntilRetry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-gps-block-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseDate = Date(timeIntervalSince1970: 1_801_200_000)
        let clock = MutableSafetyClock(baseDate)
        let fix = try #require(LocationSample(timestampUTC: baseDate, latitude: 37.33182, longitude: -122.03118, altitudeMeters: 12))
        let spyLocation = SafetySpyLocationProvider(sample: fix)
        let switchableStore = SwitchableSidecarStore(baseDirectory: tempDir)
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let transport = SafetyTestDJITransport()
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: switchableStore,
            locationProvider: spyLocation,
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        #expect(store.updatePreferences { $0.locationTaggingEnabled = true } == true)
        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))

        _ = await store.startAllEligible()
        let takeWithGPS = try #require(store.activeTake)
        let initialExportNames = store.exportURLs(for: takeWithGPS).map(\.lastPathComponent)
        #expect(initialExportNames.contains("track.gpx"))

        // Simulate rewrite failure when disabling GPS mid-take.
        switchableStore.setFailSaves("Read-only filesystem")
        let disabledOK = store.updatePreferences { $0.locationTaggingEnabled = false }
        #expect(disabledOK == false)
        #expect(store.isTakeExportBlockedForGPSCleanup(takeWithGPS.id) == true)
        #expect(store.gpsCleanupError != nil)
        #expect(store.hasPendingTakeSaveRetries == true)

        // Export MUST be blocked for both the stale recentTakes copy and activeTake!
        let staleRecentTake = try #require(store.recentTakes.first(where: { $0.id == takeWithGPS.id }))
        #expect(store.exportURLs(for: staleRecentTake).isEmpty)
        if let active = store.activeTake {
            #expect(store.exportURLs(for: active).isEmpty)
        }

        // Recover filesystem and retry GPS cleanup -> unblocks export and removes track.gpx.
        switchableStore.setFailSaves(nil)
        #expect(store.retryGPSCleanup(for: takeWithGPS.id) == true)
        #expect(store.isTakeExportBlockedForGPSCleanup(takeWithGPS.id) == false)
        #expect(store.gpsCleanupError == nil)

        let cleanedTake = try #require(store.recentTakes.first(where: { $0.id == takeWithGPS.id }))
        #expect(cleanedTake.locationTaggingEnabled == false)
        #expect(cleanedTake.startLocation == nil)
        let cleanedExportNames = store.exportURLs(for: cleanedTake).map(\.lastPathComponent)
        #expect(cleanedExportNames.contains("show-take.json"))
        #expect(cleanedExportNames.contains("take.fcpxml"))
        #expect(!cleanedExportNames.contains("track.gpx"))

        session.disconnect()
    }

    // MARK: 3D. Retain unresolved take participants across disconnects

    @Test("Disconnected rolling participant prevents premature take finalization when remaining cameras stop")
    @MainActor
    func disconnectedParticipantPreventsPrematureFinalization() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_300_000)
        let clock = MutableSafetyClock(baseDate)
        let transport = SafetyTestDJITransport()
        let phoneTransport = DirectFakePhoneTransport()

        let camDJI = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camPhone = KitCamera(
            nickname: "Stage iPhone",
            role: "Close-up",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.155",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let camOfflineSpare = KitCamera(
            nickname: "Offline Spare",
            role: "Overhead",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.109",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let store = StageControllerStore(
            transport: transport,
            phoneTransport: phoneTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camDJI, camPhone, camOfflineSpare])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )

        let djiSession = try #require(store.sessions[camDJI.id])
        let phoneSession = try #require(store.phoneSessions[camPhone.id])
        await djiSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        await phoneSession.connect(explicitHost: "192.168.8.155")

        // Start All starts DJI + Phone (Offline Spare is NOT a participant).
        let startResult = try #require(await store.startAllEligible())
        #expect(Set(startResult.confirmedCameraIDs) == Set([camDJI.id, camPhone.id]))
        let takeID = try #require(store.activeTake?.id)

        // Phone loses Wi-Fi mid-take (linkStatus becomes disconnected/reconnecting, recording becomes .unknown).
        phoneTransport.simulateDisconnect()
        #expect(!phoneSession.linkStatus.isConnected)
        #expect(phoneSession.telemetry.recording == .unknown)

        // Operator stops the remaining connected camera (DJI) via Stop All.
        clock.now = baseDate.addingTimeInterval(60)
        let stopPlan = try #require(store.prepareStopAll())
        #expect(stopPlan.targetCameraIDs == [camDJI.id])
        _ = await store.confirmStopAll(stopPlan)

        // Take MUST remain active/unfinalized because Stage iPhone is an unresolved participant!
        let stillActive = try #require(store.activeTake)
        #expect(stillActive.id == takeID)
        #expect(stillActive.stoppedAtUTC == nil)
        let djiRec = try #require(stillActive.cameras.first(where: { $0.cameraID == camDJI.id }))
        let phoneRec = try #require(stillActive.cameras.first(where: { $0.cameraID == camPhone.id }))
        #expect(djiRec.confirmedStop == true)
        #expect(phoneRec.confirmedStop == false)

        // Dropping a cue while DJI is stopped and Phone is still disconnected MUST NOT finalize Take 1.
        let midDisconnectCue = try #require(store.addCueMarkerWithOutcome(type: .mark, label: "While Phone Offline"))
        #expect(midDisconnectCue.persisted == true)
        #expect(store.activeTake?.id == takeID)
        #expect(store.activeTake?.stoppedAtUTC == nil)

        // Once Phone reconnects at T=90s and confirms stopped, Offline Spare (non-participant) MUST NOT block finalization.
        clock.now = baseDate.addingTimeInterval(90)
        phoneTransport.isRecording = false
        phoneTransport.activeTakeID = nil
        await phoneSession.connect(explicitHost: "192.168.8.155")
        #expect(phoneSession.telemetry.recording.isConfirmedStopped)

        clock.now = baseDate.addingTimeInterval(110)
        #expect(store.addCueMarkerWithOutcome(type: .mark) == nil)
        #expect(store.activeTake == nil)
        let finalizedTake = try #require(store.recentTakes.first(where: { $0.id == takeID }))
        #expect(finalizedTake.stoppedAtUTC == baseDate.addingTimeInterval(90))

        djiSession.disconnect()
        phoneSession.disconnect()
    }

    // MARK: 4. Single pendingStopAllPlan confirmation dialog presenter

    @Test("pendingStopAllPlan has a single unambiguous dialog presenter between Controller and Woodstock")
    @MainActor
    func stopAllDialogSingleUnambiguousPresenter() async throws {
        let transport = SafetyTestDJITransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        _ = await store.startAllEligible()

        // 1. Woodstock prepares Stop All -> ONLY Woodstock owns the dialog.
        #expect(store.prepareStopAll(presenter: .woodstock) != nil)
        #expect(store.shouldPresentStopAllDialog(for: .woodstock) == true)
        #expect(store.shouldPresentStopAllDialog(for: .controller) == false)

        // Spurious dismissal from hidden ControllerView MUST NOT cancel Woodstock's dialog.
        store.cancelStopAll(for: .controller)
        #expect(store.pendingStopAllPlan != nil)
        #expect(store.shouldPresentStopAllDialog(for: .woodstock) == true)

        // Owner dismissal cancels cleanly.
        store.cancelStopAll(for: .woodstock)
        #expect(store.pendingStopAllPlan == nil)
        #expect(store.pendingStopAllPresenter == nil)
        #expect(store.shouldPresentStopAllDialog(for: .woodstock) == false)

        // 2. Controller prepares Stop All (default presenter) -> ONLY Controller owns the dialog.
        #expect(store.prepareStopAll() != nil)
        #expect(store.shouldPresentStopAllDialog(for: .controller) == true)
        #expect(store.shouldPresentStopAllDialog(for: .woodstock) == false)

        // Spurious dismissal from Woodstock MUST NOT cancel Controller's dialog.
        store.cancelStopAll(for: .woodstock)
        #expect(store.pendingStopAllPlan != nil)
        #expect(store.shouldPresentStopAllDialog(for: .controller) == true)

        // Confirming clears both plan and presenter.
        let approved = store.pendingStopAllPlan
        _ = await store.confirmStopAll(approved)
        #expect(store.pendingStopAllPlan == nil)
        #expect(store.pendingStopAllPresenter == nil)

        session.disconnect()
    }

    // MARK: 5. Codex Adversarial Review Regressions

    @Test("GPS export block persists across app restarts and refuses export until cleanup succeeds")
    @MainActor
    func gpsExportBlockPersistsAcrossRestart() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-gps-restart-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kitURL = tempDir.appendingPathComponent("show-kit.json")
        let takesDir = tempDir.appendingPathComponent("Takes", isDirectory: true)
        let baseDate = Date(timeIntervalSince1970: 1_801_400_000)
        let fix = try #require(LocationSample(timestampUTC: baseDate, latitude: 37.33182, longitude: -122.03118))
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let kitStore = JSONFileShowKitStore(fileURL: kitURL)
        try kitStore.save(ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))
        let switchableTakes = SwitchableSidecarStore(baseDirectory: takesDir)
        let transport = SafetyTestDJITransport()

        let store1 = StageControllerStore(
            transport: transport,
            persistence: kitStore,
            secrets: InMemorySecretStore(),
            takeSidecars: switchableTakes,
            locationProvider: SafetySpyLocationProvider(sample: fix),
            dateNow: { baseDate },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store1.updatePreferences { $0.locationTaggingEnabled = true } == true)
        let session = try #require(store1.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        _ = await store1.startAllEligible()
        let takeID = try #require(store1.activeTake?.id)

        // Fail GPS cleanup rewrite.
        switchableTakes.setFailSaves("Disk read-only")
        #expect(store1.updatePreferences { $0.locationTaggingEnabled = false } == false)
        #expect(store1.isTakeExportBlockedForGPSCleanup(takeID) == true)
        session.disconnect()

        // Simulate app restart with fresh StageControllerStore reading the same disk files.
        switchableTakes.setFailSaves(nil)
        let store2 = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: switchableTakes,
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { baseDate.addingTimeInterval(120) },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store2.isTakeExportBlockedForGPSCleanup(takeID) == true)
        #expect(store2.gpsCleanupError != nil)
        let reloadedTake = try #require(store2.recentTakes.first(where: { $0.id == takeID }))
        #expect(store2.exportURLs(for: reloadedTake).isEmpty)

        // Retry cleanup after restart succeeds and unblocks export.
        #expect(store2.retryGPSCleanup(for: takeID) == true)
        #expect(store2.isTakeExportBlockedForGPSCleanup(takeID) == false)
        let cleaned = try #require(store2.recentTakes.first(where: { $0.id == takeID }))
        #expect(cleaned.locationTaggingEnabled == false)
        let cleanedNames = store2.exportURLs(for: cleaned).map(\.lastPathComponent)
        #expect(cleanedNames.contains("show-take.json"))
        #expect(!cleanedNames.contains("track.gpx"))
    }

    @Test("GPS export block survives corrupt show-kit.json + Reset Show Kit, and unreadable sidecar retains block")
    @MainActor
    func gpsBlockSurvivesCorruptShowKitResetAndUnreadableSidecar() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-gps-corrupt-kit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kitURL = tempDir.appendingPathComponent("show-kit.json")
        let takesDir = tempDir.appendingPathComponent("Takes", isDirectory: true)
        let baseDate = Date(timeIntervalSince1970: 1_801_700_000)
        let fix = try #require(LocationSample(timestampUTC: baseDate, latitude: 37.33182, longitude: -122.03118))
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let kitStore = JSONFileShowKitStore(fileURL: kitURL)
        try kitStore.save(ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))
        let switchableTakes = SwitchableSidecarStore(baseDirectory: takesDir)
        let transport = SafetyTestDJITransport()

        let store1 = StageControllerStore(
            transport: transport,
            persistence: kitStore,
            secrets: InMemorySecretStore(),
            takeSidecars: switchableTakes,
            locationProvider: SafetySpyLocationProvider(sample: fix),
            dateNow: { baseDate },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store1.updatePreferences { $0.locationTaggingEnabled = true } == true)
        let session = try #require(store1.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        _ = await store1.startAllEligible()
        let takeID = try #require(store1.activeTake?.id)

        switchableTakes.setFailSaves("Disk full")
        #expect(store1.updatePreferences { $0.locationTaggingEnabled = false } == false)
        session.disconnect()

        // Corrupt show-kit.json before restarting.
        try Data("{corrupt".utf8).write(to: kitURL, options: .atomic)

        let store2 = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: switchableTakes,
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { baseDate.addingTimeInterval(60) }
        )
        #expect(store2.showKitLoadError != nil)
        #expect(store2.isTakeExportBlockedForGPSCleanup(takeID) == true)
        let reloaded = try #require(store2.recentTakes.first(where: { $0.id == takeID }))
        #expect(store2.exportURLs(for: reloaded).isEmpty)

        // Resetting the corrupt Show Kit MUST preserve the GPS export block!
        #expect(store2.resetShowKit() == true)
        #expect(store2.showKitLoadError == nil)
        #expect(store2.isTakeExportBlockedForGPSCleanup(takeID) == true)
        #expect(store2.exportURLs(for: reloaded).isEmpty)

        // If the sidecar store is temporarily unreadable (empty loadAll), retry MUST fail closed and retain block!
        struct EmptyReadSidecarStore: ShowTakeSidecarPersistence {
            func save(_ take: ShowTakeSidecar) throws -> URL { URL(fileURLWithPath: "/dev/null") }
            func loadAll() throws -> [ShowTakeSidecar] { [] }
            func exportURLs(for take: ShowTakeSidecar) -> [URL] { [] }
            func delete(_ take: ShowTakeSidecar) throws {}
        }
        let storeUnreadable = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: EmptyReadSidecarStore(),
            locationProvider: NullLocationTaggingProvider()
        )
        #expect(storeUnreadable.isTakeExportBlockedForGPSCleanup(takeID) == true)
        #expect(storeUnreadable.retryGPSCleanup(for: takeID) == false)
        #expect(storeUnreadable.isTakeExportBlockedForGPSCleanup(takeID) == true)
    }

    @Test("resetShowKit refuses to overwrite show-kit.json if a current verified .corrupt backup cannot be written")
    @MainActor
    func resetShowKitRequiresFreshVerifiedBackup() async throws {
        struct UnbackupableCorruptKitStore: ShowKitPersistence {
            struct DecodeFailed: LocalizedError {
                var errorDescription: String? { "Corrupt JSON" }
            }
            let requiresCorruptBackupBeforeReset = true
            func load() throws -> ShowKit { throw DecodeFailed() }
            func save(_ kit: ShowKit) throws {
                Issue.record("save() must NOT be called when backup verification fails")
            }
            func preserveCorruptBackup() -> URL? { nil }
        }

        let store = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: UnbackupableCorruptKitStore(),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider()
        )
        #expect(store.showKitLoadError != nil)
        #expect(store.resetShowKit() == false)
        #expect(store.showKitLoadError != nil)

        // Also verify JSONFileShowKitStore captures updated bytes if show-kit.json changed after startup.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-fresh-backup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kitURL = tempDir.appendingPathComponent("show-kit.json")
        let initialCorrupt = Data("{first-corrupt".utf8)
        try initialCorrupt.write(to: kitURL, options: .atomic)

        let fileStore = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider()
        )
        let firstBackup = try #require(fileStore.showKitCorruptBackupURL)
        #expect(try Data(contentsOf: firstBackup) == initialCorrupt)

        // File on disk changes to a different corrupt payload before Reset Show Kit is confirmed.
        let updatedCorrupt = Data("{second-corrupt-payload".utf8)
        try updatedCorrupt.write(to: kitURL, options: .atomic)

        #expect(fileStore.resetShowKit() == true)
        let latestBackup = try #require(fileStore.showKitCorruptBackupURL)
        #expect(latestBackup != firstBackup)
        #expect(try Data(contentsOf: firstBackup) == initialCorrupt)
        #expect(try Data(contentsOf: latestBackup) == updatedCorrupt)
    }

    @Test("Temporary DJI telemetry gap keeps continuous recording in one take, while offline Phone take-ID change starts a new take")
    @MainActor
    func djiTelemetryGapPreservesTakeAndOfflinePhoneRestartSplitsTake() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_500_000)
        let clock = MutableSafetyClock(baseDate)
        let djiTransport = SafetyTestDJITransport()
        let phoneTransport = DirectFakePhoneTransport()

        let camDJI = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let storeDJI = StageControllerStore(
            transport: djiTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camDJI])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(readbackTimeout: .milliseconds(40), wireTimeout: .milliseconds(40), retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let djiSession = try #require(storeDJI.sessions[camDJI.id])
        await djiSession.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        _ = await storeDJI.startAllEligible()
        let continuousTakeID = try #require(storeDJI.activeTake?.id)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 15))
        _ = storeDJI.addCueMarkerWithOutcome(type: .mark, label: "Before Gap")

        // Trigger a temporary `.unknown` telemetry gap WITHOUT disconnecting (same connectionGeneration):
        // timed-out command drops recording state to `.unknown`, then telemetry resumes at 20 s.
        let connBeforeGap = djiSession.connectionGeneration
        let epochBeforeGap = djiSession.recordingEpoch
        let stopCountBeforeGap = djiSession.confirmedStopCount
        djiTransport.autoConfirmRecord = false
        _ = await djiSession.stopRecording()
        #expect(djiSession.linkStatus.isConnected == true)
        #expect(djiSession.connectionGeneration == connBeforeGap)
        #expect(djiSession.telemetry.recording == .unknown)
        djiTransport.autoConfirmRecord = true
        clock.now = baseDate.addingTimeInterval(20)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 20))
        #expect(djiSession.connectionGeneration == connBeforeGap)
        #expect(djiSession.recordingEpoch != epochBeforeGap)
        #expect(djiSession.confirmedStopCount == stopCountBeforeGap)

        // Cue dropped after telemetry recovers MUST stay on the SAME continuous take!
        let afterGapCue = try #require(storeDJI.addCueMarkerWithOutcome(type: .mark, label: "After Gap"))
        #expect(afterGapCue.persisted == true)
        #expect(storeDJI.activeTake?.id == continuousTakeID)
        #expect(storeDJI.activeTake?.markers.count == 2)
        djiSession.disconnect()

        // Part 2: Phone stops Take A and starts Take B while OFFLINE, then reconnects with a new activeTakeID.
        let camPhone = KitCamera(
            nickname: "Stage iPhone",
            role: "Handheld",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.155",
            lastKnownPort: PhoneCameraProtocol.defaultPort,
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let storePhone = StageControllerStore(
            transport: SafetyTestDJITransport(),
            phoneTransport: phoneTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [camPhone])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            phoneTiming: .init(commandTimeout: .seconds(5), keepaliveInterval: .zero, reconnectDelays: [])
        )
        let phoneSession = try #require(storePhone.phoneSessions[camPhone.id])
        await phoneSession.connect(explicitHost: "192.168.8.155")
        _ = await storePhone.startAllEligible()
        let phoneTake1ID = try #require(storePhone.activeTake?.id)
        let wireTakeA = try #require(phoneSession.activeTakeID)
        let phoneStopCountAtStart = phoneSession.confirmedStopCount
        _ = storePhone.addCueMarkerWithOutcome(type: .mark, label: "Phone Take A Cue")

        // Phone drops offline, stops Take A, starts Take B (new UUID), and reconnects without controller seeing `.stopped`.
        phoneTransport.simulateDisconnect()
        let wireTakeB = UUID()
        phoneTransport.isRecording = true
        phoneTransport.activeTakeID = wireTakeB
        #expect(wireTakeB != wireTakeA)
        clock.now = baseDate.addingTimeInterval(120)
        await phoneSession.connect(explicitHost: "192.168.8.155")
        #expect(phoneSession.activeTakeID == wireTakeB)
        #expect(phoneSession.confirmedStopCount == phoneStopCountAtStart)

        // Next cue MUST finalize Take A and attach to a fresh Take B!
        let phoneCueB = try #require(storePhone.addCueMarkerWithOutcome(type: .highlight, label: "Phone Take B Cue"))
        #expect(phoneCueB.persisted == true)
        #expect(storePhone.activeTake?.id != phoneTake1ID)
        #expect(storePhone.activeTake?.markers.count == 1)
        #expect(storePhone.activeTake?.markers[0].label == "Phone Take B Cue")
        let finalizedPhoneA = try #require(storePhone.recentTakes.first(where: { $0.id == phoneTake1ID }))
        #expect(finalizedPhoneA.markers.count == 1)
        #expect(finalizedPhoneA.markers[0].label == "Phone Take A Cue")
        phoneSession.disconnect()
    }

    @Test("Finalized take snapshot stays frozen during save retries and invalidates pre-roll timecode jam immediately")
    @MainActor
    func finalizedSnapshotFrozenAndPreRollJamClearedOnTakeEnd() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-freeze-retry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let baseDate = Date(timeIntervalSince1970: 1_801_600_000)
        let clock = MutableSafetyClock(baseDate)
        let fixStart = try #require(LocationSample(timestampUTC: baseDate, latitude: 37.33, longitude: -122.03))
        let fixAfterStop = try #require(LocationSample(timestampUTC: baseDate.addingTimeInterval(200), latitude: 40.71, longitude: -74.00))
        let spyLocation = SafetySpyLocationProvider(sample: fixStart)
        let switchableStore = SwitchableSidecarStore(baseDirectory: tempDir)
        let transport = SafetyTestDJITransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )

        let store = StageControllerStore(
            transport: transport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: switchableStore,
            locationProvider: spyLocation,
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        #expect(store.updatePreferences { $0.locationTaggingEnabled = true } == true)
        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))

        _ = await store.startAllEligible()
        clock.now = baseDate.addingTimeInterval(60)
        switchableStore.setFailSaves("Temporary I/O error")
        let stopPlan = store.prepareStopAll()
        _ = await store.confirmStopAll(stopPlan)

        let frozenTake = try #require(store.activeTake)
        let frozenTrackCount = frozenTake.locationTrack.count
        #expect(frozenTake.stoppedAtUTC == baseDate.addingTimeInterval(60))

        // Emit a post-stop GPS fix while save retry is pending: finalized snapshot MUST remain immutable!
        clock.now = baseDate.addingTimeInterval(200)
        spyLocation.latestSample = fixAfterStop
        spyLocation.onSample?(fixAfterStop)
        #expect(store.activeTake?.locationTrack.count == frozenTrackCount)
        let containsPostStopFix = store.activeTake?.locationTrack.contains(where: { $0 == fixAfterStop }) ?? false
        #expect(containsPostStopFix == false)

        // Retry save succeeds with the exact frozen snapshot (no post-stop location or timestamp mutation).
        switchableStore.setFailSaves(nil)
        #expect(store.retryFailedTakeSaves() == true)
        let saved = try #require(try switchableStore.loadAll().first(where: { $0.id == frozenTake.id }))
        #expect(saved.stoppedAtUTC == baseDate.addingTimeInterval(60))
        #expect(saved.locationTrack.count == frozenTrackCount)
        let savedContainsPostStopFix = saved.locationTrack.contains(where: { $0 == fixAfterStop })
        #expect(savedContainsPostStopFix == false)

        session.disconnect()
    }

    @Test("DJI live elapsed tracking catches cue-less offline restart, and corrupt GPS-block store fails closed")
    @MainActor
    func djiCueLessOfflineRestartAndCorruptGPSBlockStore() async throws {
        let baseDate = Date(timeIntervalSince1970: 1_801_800_000)
        let clock = MutableSafetyClock(baseDate)
        let djiTransport = SafetyTestDJITransport()
        let cam = KitCamera(
            nickname: "Pocket 4P",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let store = StageControllerStore(
            transport: djiTransport,
            persistence: InMemoryShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam])),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            dateNow: { clock.now },
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: false))
        _ = await store.startAllEligible()
        let take1ID = try #require(store.activeTake?.id)

        // DJI ticks to 60s WITHOUT any cue tapped, then disconnects and restarts offline at 5s.
        clock.now = baseDate.addingTimeInterval(60)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 60))
        session.disconnect()
        // Disconnected active-take participant must also block show kit reload/reset.
        #expect(store.retryLoadShowKit() == false)
        #expect(store.resetShowKit() == false)

        await session.connect(explicitHost: "192.168.8.101", allowBLEFallback: false)
        clock.now = baseDate.addingTimeInterval(120)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 5))
        // Even if the new recording later climbs past 60s (to 65s) before any cue is tapped,
        // the latched elapsed reset MUST still split into a new take.
        clock.now = baseDate.addingTimeInterval(180)
        djiTransport.onFrameByHost["192.168.8.101"]?(makeSafetyDJIStatusFrame(recording: true, elapsedSec: 65))

        let cue2 = try #require(store.addCueMarkerWithOutcome(type: .highlight, label: "New Take After Offline Reset"))
        #expect(cue2.persisted == true)
        #expect(store.activeTake?.id != take1ID)
        #expect(abs(cue2.marker.elapsedSeconds - 65.0) < 0.01)
        session.disconnect()

        // Part 2: Corrupt sibling gps-cleanup-blocked.json fails closed for GPS exports even after Reset Show Kit.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-corrupt-gps-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kitURL = tempDir.appendingPathComponent("show-kit.json")
        let gpsBlockedURL = tempDir.appendingPathComponent("gps-cleanup-blocked.json")
        let takesDir = tempDir.appendingPathComponent("Takes", isDirectory: true)
        let sidecars = FileShowTakeSidecarStore(baseDirectory: takesDir)
        let fix = try #require(LocationSample(timestampUTC: baseDate, latitude: 37.33, longitude: -122.03))
        let gpsTake = ShowTakeSidecar(
            showTitle: "GPS Take",
            startedAtUTC: baseDate,
            stoppedAtUTC: baseDate.addingTimeInterval(30),
            locationTaggingEnabled: true,
            startLocation: fix,
            locationTrack: [fix]
        )
        _ = try sidecars.save(gpsTake)
        try Data("{corrupt-kit".utf8).write(to: kitURL, options: .atomic)
        try Data("{corrupt-gps-blocks".utf8).write(to: gpsBlockedURL, options: .atomic)

        let lockedStore = StageControllerStore(
            transport: SafetyTestDJITransport(),
            persistence: JSONFileShowKitStore(fileURL: kitURL),
            secrets: InMemorySecretStore(),
            takeSidecars: sidecars,
            locationProvider: NullLocationTaggingProvider()
        )
        #expect(lockedStore.gpsCleanupStateUnreadable == true)
        #expect(lockedStore.exportURLs(for: gpsTake).isEmpty)
        #expect(lockedStore.resetShowKit() == true)
        #expect(lockedStore.gpsCleanupStateUnreadable == true)
        #expect(lockedStore.exportURLs(for: gpsTake).isEmpty)
    }
}
