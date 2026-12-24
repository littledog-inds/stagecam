import Foundation
import Observation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Direct Unit Test Doubles for TakeCoordinator

@MainActor
private final class TakeCoordDJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? { isClosed ? nil : 1 }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class TakeCoordDJITransport: DJIStationTransport {
    var handlesByHost: [String: TakeCoordDJIHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = TakeCoordDJIHandle(host: host)
        handlesByHost[host] = handle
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
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeTakeCoordDJIStatusFrame(
    recording: Bool,
    elapsedSec: UInt16 = 0,
    fpsCode: UInt8 = 0
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    if recording && elapsedSec > 0 {
        payload[29] = UInt8(elapsedSec & 0xFF)
        payload[30] = UInt8((elapsedSec >> 8) & 0xFF)
    }
    if fpsCode != 0 {
        payload[44] = fpsCode
    }
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

@MainActor
private final class TakeCoordPhoneTransport: PhoneCameraTransport {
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
            var decoder = PhoneCameraFrameDecoder()
            let frames = try decoder.append(data)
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

    var handle: FakeHandle?
    var onData: (@MainActor (Data) -> Void)?
    let nodeID = UUID()
    var isRecording = false
    var activeTakeID: UUID?
    var elapsedSec: Int = 0
    var metadataExtensionVersion: Int? = PhoneCameraProtocol.metadataExtensionVersion

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}

    func currentStatus() -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: "Stage iPhone",
            modelName: "iPhone17,1",
            osVersion: "26.0",
            isRecording: isRecording,
            recordingElapsedSeconds: isRecording ? elapsedSec : 0,
            activeTakeID: isRecording ? activeTakeID : nil,
            activeLens: .wide,
            availableLenses: [PhoneLensDescriptor(lens: .wide, zoomFactor: 1.0)],
            resolution: .p4K,
            frameRate: 30,
            movieFragmentIntervalSeconds: 2.0,
            batteryPercent: 88,
            isCharging: false,
            storageFreeMB: 30_000,
            storageTotalMB: 128_000,
            recordRemainingSeconds: 3600,
            thermalState: .nominal,
            timecode: "12:00:00:00",
            audioLeftDBFS: -20,
            audioRightDBFS: -20,
            isPreviewStreaming: false,
            serverPort: PhoneCameraProtocol.defaultPort,
            metadataExtensionVersion: metadataExtensionVersion
        )
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor @Sendable (Data) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.160", port: PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor @Sendable (Data) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let h = FakeHandle(host: host, port: port)
        h.onClosed = { onDisconnect(nil) }
        self.handle = h
        self.onData = onData
        h.onCommand = { [weak self] cmd in
            guard let self else { return }
            if case .hello = cmd {
                if let encoded = try? PhoneCameraFrameCodec.encodeEvent(.welcome(
                    protocolVersion: Int(PhoneCameraProtocol.protocolVersion),
                    status: self.currentStatus()
                )) {
                    onData(encoded)
                }
            }
        }
        return h
    }

    func sendStatus(recording: Bool, takeID: UUID?, elapsedSec: Int = 0) {
        self.isRecording = recording
        self.activeTakeID = takeID
        self.elapsedSec = elapsedSec
        if let bytes = try? PhoneCameraFrameCodec.encodeEvent(.status(currentStatus())) {
            onData?(bytes)
        }
    }
}

private final class TakeCoordSwitchableSidecarStore: ShowTakeSidecarPersistence, @unchecked Sendable {
    struct SimulatedError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private let underlying: FileShowTakeSidecarStore
    private var failError: String?
    private(set) var fullSaveCount = 0
    private(set) var manifestSaveCount = 0

    init(baseDirectory: URL) {
        self.underlying = FileShowTakeSidecarStore(baseDirectory: baseDirectory)
    }

    func setFail(_ message: String?) {
        lock.withLock { failError = message }
    }

    func save(_ take: ShowTakeSidecar) throws -> URL {
        let err: String? = lock.withLock {
            fullSaveCount += 1
            return failError
        }
        if let err { throw SimulatedError(message: err) }
        return try underlying.save(take)
    }

    func saveManifestOnly(_ take: ShowTakeSidecar) throws -> URL {
        let err: String? = lock.withLock {
            manifestSaveCount += 1
            return failError
        }
        if let err { throw SimulatedError(message: err) }
        return try underlying.saveManifestOnly(take)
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
private final class TakeCoordSpyLocationProvider: LocationTaggingProvider {
    var latestSample: LocationSample?
    var onSample: (@MainActor (LocationSample) -> Void)?
    var onStatusChanged: (@MainActor (LocationTaggingStatus) -> Void)?
    var status: LocationTaggingStatus = .disabled
    private(set) var isActive = false
    private(set) var isTakeActive = false
    private(set) var isAppInBackground = false

    func setEnabled(_ enabled: Bool) {
        isActive = enabled
        status = enabled ? .active : .disabled
        onStatusChanged?(status)
    }

    func setTakeActive(_ active: Bool) {
        isTakeActive = active
    }

    func setAppInBackground(_ inBackground: Bool) {
        isAppInBackground = inBackground
    }

    func emit(_ sample: LocationSample) {
        latestSample = sample
        onSample?(sample)
    }
}

private final class TakeCoordClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ initial: Date) { self.current = initial }
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

// MARK: - Direct TakeCoordinator Unit Tests

@Suite("TakeCoordinator Direct Lifecycle, Cues, Continuity & GPS Tests (#176)")
struct TakeCoordinatorTests {

    @MainActor
    private func makeDJISession(
        nickname: String,
        host: String,
        transport: TakeCoordDJITransport
    ) -> (KitCamera, DJIStationSession) {
        let cam = KitCamera(
            nickname: nickname,
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            modelId: 0x0017,
            lastKnownHost: host
        )
        let session = DJIStationSession(
            camera: cam,
            transport: transport,
            bluetoothGate: BluetoothSerialGate(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .seconds(60))
        )
        return (cam, session)
    }

    @MainActor
    private func makeHarness(
        kit: ShowKit,
        sessions: @escaping @MainActor () -> [ManagedCameraSession],
        clock: TakeCoordClock,
        sidecarStore: TakeCoordSwitchableSidecarStore,
        locationProvider: TakeCoordSpyLocationProvider = TakeCoordSpyLocationProvider(),
        blockedIDsBox: @escaping @MainActor () throws -> Set<UUID> = { [] },
        saveBlockedIDs: @escaping @MainActor (Set<UUID>) throws -> Void = { _ in },
        onPreRollInvalidate: @escaping @MainActor () -> Void = {},
        onNewTakeStarted: @escaping @MainActor () -> Void = {}
    ) -> (
        coordinator: TakeCoordinator,
        getKit: () -> ShowKit,
        setKit: (ShowKit) -> Void,
        getLastError: () -> String?,
        logStore: SessionLogStore
    ) {
        var mutableKit = kit
        var lastError: String?
        let tempLog = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-\(UUID().uuidString).log")
        let logStore = SessionLogStore(fileURL: tempLog)
        let notifications = ActivityNotificationController(
            logStore: logStore,
            lifespan: kit.preferences.notificationLifespan,
            dateNow: { clock.now }
        )
        let coordinator = TakeCoordinator(
            initialKit: mutableKit,
            takeSidecars: sidecarStore,
            locationProvider: locationProvider,
            activityLog: logStore,
            notifications: notifications,
            dateNow: { clock.now },
            sessionsProvider: sessions,
            kitProvider: { mutableKit },
            loadGPSCleanupBlockedTakeIDs: blockedIDsBox,
            saveGPSCleanupBlockedTakeIDs: saveBlockedIDs,
            persistKitGPSCleanupBlockedTakeIDs: { sortedIDs in
                mutableKit.gpsCleanupBlockedTakeIDs = sortedIDs
            },
            mutateKitForTake: { mutate in
                _ = mutate(&mutableKit)
            },
            invalidatePreRollJam: onPreRollInvalidate,
            onNewTakeStarted: onNewTakeStarted,
            getLastError: { lastError },
            setLastError: { lastError = $0 }
        )
        return (
            coordinator,
            { mutableKit },
            { mutableKit = $0 },
            { lastError },
            logStore
        )
    }

    @Test("beginOrExtendTakeSidecar assigns monotonic take numbers, aliases, and merges late-joining cameras")
    @MainActor
    func beginAndExtendTakeSidecar() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-ext-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = TakeCoordDJITransport()
        let (camA, sessA) = makeDJISession(nickname: "Cam A", host: "192.168.8.101", transport: transport)
        let (camB, sessB) = makeDJISession(nickname: "Cam B", host: "192.168.8.102", transport: transport)
        await sessA.connect(explicitHost: camA.lastKnownHost, allowBLEFallback: false)
        await sessB.connect(explicitHost: camB.lastKnownHost, allowBLEFallback: false)

        let baseTime = Date(timeIntervalSince1970: 1_750_000_000)
        let clock = TakeCoordClock(baseTime)
        let sidecars = TakeCoordSwitchableSidecarStore(baseDirectory: tempDir)
        var newTakeCallbacks = 0

        let harness = makeHarness(
            kit: ShowKit(cameras: [camA, camB]),
            sessions: { [.dji(sessA), .dji(sessB)] },
            clock: clock,
            sidecarStore: sidecars,
            onNewTakeStarted: { newTakeCallbacks += 1 }
        )
        let coord = harness.coordinator

        // Cam A rolls first.
        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 2))
        coord.beginOrExtendTakeSidecar(confirmedStartIDs: [camA.id], anchoredStartUTC: baseTime)

        let firstTake = try #require(coord.activeTake)
        #expect(firstTake.takeNumber == 1)
        #expect(firstTake.cameras.count == 1)
        #expect(firstTake.cameras[0].cameraID == camA.id)
        #expect(firstTake.cameras[0].cameraAlias != nil)
        #expect(newTakeCallbacks == 1)
        #expect(coord.currentTakeStartUTCForActiveRecording == baseTime)

        // Add a cue marker, then join Cam B into the same active take 10s later.
        clock.now = baseTime.addingTimeInterval(10)
        let cueOutcome = try #require(coord.addCueMarkerWithOutcome(type: .highlight, label: "Act 1"))
        #expect(cueOutcome.persisted)
        #expect(cueOutcome.marker.elapsedSeconds == 10)

        transport.onFrameByHost[camB.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 1))
        coord.beginOrExtendTakeSidecar(
            confirmedStartIDs: [camB.id],
            anchoredStartUTC: clock.now,
            perCameraStartUTC: [camB.id: clock.now]
        )

        let extended = try #require(coord.activeTake)
        #expect(extended.id == firstTake.id)
        #expect(extended.takeNumber == 1)
        #expect(extended.cameras.count == 2)
        #expect(extended.markers.count == 1)
        #expect(newTakeCallbacks == 1)
        let camBRecord = try #require(extended.cameras.first { $0.cameraID == camB.id })
        #expect(camBRecord.startedAtUTC == clock.now)
        #expect(camBRecord.cameraAlias != nil)
    }

    @Test("Elapsed high-water mark detects backward reset and prevents stale take re-merge")
    @MainActor
    func elapsedResetBreaksContinuityAndStartsFreshTake() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-reset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = TakeCoordDJITransport()
        let (camA, sessA) = makeDJISession(nickname: "Cam A", host: "192.168.8.111", transport: transport)
        await sessA.connect(explicitHost: camA.lastKnownHost, allowBLEFallback: false)

        let baseTime = Date(timeIntervalSince1970: 1_750_001_000)
        let clock = TakeCoordClock(baseTime)
        let sidecars = TakeCoordSwitchableSidecarStore(baseDirectory: tempDir)

        let harness = makeHarness(
            kit: ShowKit(cameras: [camA]),
            sessions: { [.dji(sessA)] },
            clock: clock,
            sidecarStore: sidecars
        )
        let coord = harness.coordinator

        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 20))
        coord.beginOrExtendTakeSidecar(confirmedStartIDs: [camA.id], anchoredStartUTC: baseTime)
        let take1 = try #require(coord.activeTake)
        #expect(coord.isParticipantContinuousInActiveTake(session: .dji(sessA)))

        // Advance elapsed to 30s, then simulate an unseen stop+restart resetting elapsed to 3s.
        coord.recordParticipantElapsedObserved(cameraID: camA.id, elapsedSeconds: 30)
        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 3))
        coord.recordParticipantElapsedObserved(cameraID: camA.id, elapsedSeconds: 3)

        // Even if elapsed later climbs past 30s, continuity remains broken until a new take starts.
        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 35))
        #expect(!coord.isParticipantContinuousInActiveTake(session: .dji(sessA)))

        clock.now = baseTime.addingTimeInterval(60)
        let cue = try #require(coord.addCueMarkerWithOutcome(type: .mark, label: "New Take Mark"))
        #expect(cue.persisted)

        let take2 = try #require(coord.activeTake)
        #expect(take2.id != take1.id)
        #expect(take2.takeNumber == 2)
        let hasFinalizedTake1 = coord.recentTakes.contains { $0.id == take1.id && $0.stoppedAtUTC != nil }
        #expect(hasFinalizedTake1)
    }

    @Test("Finalization retains snapshot on disk failure, freezes stop metadata, invalidates jam once, and clears on retry")
    @MainActor
    func finalizeFailureRetainsAndRetriesCleanly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-retry-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = TakeCoordDJITransport()
        let (camA, sessA) = makeDJISession(nickname: "Cam A", host: "192.168.8.121", transport: transport)
        await sessA.connect(explicitHost: camA.lastKnownHost, allowBLEFallback: false)

        let baseTime = Date(timeIntervalSince1970: 1_750_002_000)
        let clock = TakeCoordClock(baseTime)
        let sidecars = TakeCoordSwitchableSidecarStore(baseDirectory: tempDir)
        var jamInvalidations = 0

        let harness = makeHarness(
            kit: ShowKit(cameras: [camA]),
            sessions: { [.dji(sessA)] },
            clock: clock,
            sidecarStore: sidecars,
            onPreRollInvalidate: { jamInvalidations += 1 }
        )
        let coord = harness.coordinator

        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 5))
        coord.beginOrExtendTakeSidecar(confirmedStartIDs: [camA.id], anchoredStartUTC: baseTime)
        let takeID = try #require(coord.activeTake?.id)

        // Record an actual Live Director cue while active so we can verify finalized snapshot immutability.
        let existingCue = LiveDirectorCue(
            timestampUTC: baseTime.addingTimeInterval(15),
            elapsedSeconds: 15,
            targetCameraID: camA.id,
            targetAngleName: "Cam A",
            reason: "Manual cut"
        )
        #expect(coord.recordLiveDirectorCue(existingCue))
        #expect(coord.activeTake?.directorCues?.count == 1)

        // Stop camera and simulate disk full on finalize.
        clock.now = baseTime.addingTimeInterval(45)
        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: false))
        coord.recordParticipantStopSnapshotIfNeeded(for: .dji(sessA))

        sidecars.setFail("disk full")
        let finalizedFirst = coord.finalizeActiveTake(confirmedStopIDs: [camA.id])
        #expect(!finalizedFirst)
        #expect(jamInvalidations == 1)
        #expect(coord.activeTake?.id == takeID)
        #expect(coord.activeTake?.stoppedAtUTC == clock.now)
        #expect(coord.hasPendingTakeSaveRetries)
        #expect(coord.pendingFailedTakeSaves.count == 1)
        #expect(coord.takeSidecarSaveError != nil)

        // Live Director cue removal must refuse to mutate an existing cue on a finalized snapshot retained for retry.
        #expect(!coord.removeLiveDirectorCue(id: existingCue.id))
        let stillHasExistingCue = coord.activeTake?.directorCues?.contains(where: { $0.id == existingCue.id }) ?? false
        #expect(stillHasExistingCue)

        // Retry later when disk recovers: stop timestamp stays frozen and jam is NOT invalidated again.
        let originalStopUTC = coord.activeTake?.stoppedAtUTC
        clock.now = baseTime.addingTimeInterval(120)
        sidecars.setFail(nil)
        let retried = coord.retryFailedTakeSaves()
        #expect(retried)
        #expect(jamInvalidations == 1)
        #expect(coord.activeTake == nil)
        #expect(!coord.hasPendingTakeSaveRetries)
        #expect(coord.takeSidecarSaveError == nil)
        let savedTake = try #require(coord.recentTakes.first { $0.id == takeID })
        #expect(savedTake.stoppedAtUTC == originalStopUTC)
    }

    @Test("Live Director cues open ad-hoc takes and undo removes cue atomically")
    @MainActor
    func liveDirectorCueLifecycleAndUndo() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-dir-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = TakeCoordDJITransport()
        let (camA, sessA) = makeDJISession(nickname: "Cam A", host: "192.168.8.131", transport: transport)
        await sessA.connect(explicitHost: camA.lastKnownHost, allowBLEFallback: false)

        let baseTime = Date(timeIntervalSince1970: 1_750_003_000)
        let clock = TakeCoordClock(baseTime)
        let sidecars = TakeCoordSwitchableSidecarStore(baseDirectory: tempDir)

        let harness = makeHarness(
            kit: ShowKit(cameras: [camA]),
            sessions: { [.dji(sessA)] },
            clock: clock,
            sidecarStore: sidecars
        )
        let coord = harness.coordinator

        // Camera started individually 15s ago without Start All.
        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 15))
        let cue = LiveDirectorCue(
            timestampUTC: baseTime,
            elapsedSeconds: 15,
            targetCameraID: camA.id,
            targetAngleName: "Cam A",
            reason: "Manual cut"
        )
        #expect(coord.recordLiveDirectorCue(cue))
        #expect(coord.lastDirectorCuePersisted)
        #expect(coord.activeTake?.startedAtUTC == baseTime.addingTimeInterval(-15))
        #expect(coord.activeTake?.directorCues?.count == 1)

        #expect(coord.removeLiveDirectorCue(id: cue.id))
        #expect(coord.lastDirectorCuePersisted)
        #expect(coord.activeTake?.directorCues == nil)
    }

    @Test("Opt-in GPS records samples in place and disabling GPS fails closed on cleanup error until retry succeeds")
    @MainActor
    func optInGPSAndFailClosedCleanupBlock() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-gps-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = TakeCoordDJITransport()
        let (camA, sessA) = makeDJISession(nickname: "Cam A", host: "192.168.8.141", transport: transport)
        await sessA.connect(explicitHost: camA.lastKnownHost, allowBLEFallback: false)

        let baseTime = Date(timeIntervalSince1970: 1_750_004_000)
        let clock = TakeCoordClock(baseTime)
        let sidecars = TakeCoordSwitchableSidecarStore(baseDirectory: tempDir)
        let locProvider = TakeCoordSpyLocationProvider()

        var kit = ShowKit(cameras: [camA])
        kit.preferences.locationTaggingEnabled = true
        var persistedBlocked: Set<UUID> = []

        let harness = makeHarness(
            kit: kit,
            sessions: { [.dji(sessA)] },
            clock: clock,
            sidecarStore: sidecars,
            locationProvider: locProvider,
            blockedIDsBox: { persistedBlocked },
            saveBlockedIDs: { persistedBlocked = $0 }
        )
        let coord = harness.coordinator
        #expect(locProvider.isActive)

        transport.onFrameByHost[camA.lastKnownHost!]?(makeTakeCoordDJIStatusFrame(recording: true, elapsedSec: 1))
        coord.beginOrExtendTakeSidecar(confirmedStartIDs: [camA.id], anchoredStartUTC: baseTime)
        #expect(locProvider.isTakeActive)

        let sample1 = try #require(LocationSample(
            timestampUTC: baseTime.addingTimeInterval(2),
            latitude: 37.7749,
            longitude: -122.4194,
            horizontalAccuracyMeters: 5
        ))
        let sample2 = try #require(LocationSample(
            timestampUTC: baseTime.addingTimeInterval(3),
            latitude: 37.7750,
            longitude: -122.4195,
            horizontalAccuracyMeters: 5
        ))
        clock.now = baseTime.addingTimeInterval(2)
        locProvider.emit(sample1)
        clock.now = baseTime.addingTimeInterval(3)
        locProvider.emit(sample2)

        let takeWithGPS = try #require(coord.activeTake)
        #expect(takeWithGPS.startLocation == sample1)
        #expect(takeWithGPS.locationTrack.count == 2)

        // Simulate disk failure while disabling GPS -> must block export and fail closed.
        var updatedKit = harness.getKit()
        updatedKit.preferences.locationTaggingEnabled = false
        harness.setKit(updatedKit)
        sidecars.setFail("read-only volume")
        let cleanupOK = coord.handleLocationTaggingPreferenceChanged(
            enabled: false,
            disablingGPSForActiveTake: true
        )
        #expect(!cleanupOK)
        #expect(coord.isTakeExportBlockedForGPSCleanup(takeWithGPS.id))
        #expect(coord.exportURLs(for: takeWithGPS).isEmpty)
        #expect(persistedBlocked.contains(takeWithGPS.id))
        #expect(coord.offloadTakesSnapshot().first?.startLocation == nil)

        // Retry after volume recovers -> cleanup succeeds and unblocks export.
        sidecars.setFail(nil)
        let retryOK = coord.retryGPSCleanup(for: takeWithGPS.id)
        #expect(retryOK)
        #expect(!coord.isTakeExportBlockedForGPSCleanup(takeWithGPS.id))
        #expect(persistedBlocked.isEmpty)
        #expect(!coord.exportURLs(for: try #require(coord.activeTake)).isEmpty)
    }

    @Test("Phone take-context, bound-participant guard, live cue relay, and reconnect reconciliation (#168)")
    @MainActor
    func phoneTakeContextAndReconnectReconciliation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-coord-phone-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let phoneTransport = TakeCoordPhoneTransport()
        let phoneCam = KitCamera(
            nickname: "Stage iPhone",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone17,1",
            lastKnownHost: "192.168.8.160",
            lastKnownPort: 8443
        )
        let phoneSession = PhoneCameraSession(
            camera: phoneCam,
            transport: phoneTransport,
            controllerID: UUID(),
            controllerName: "Controller"
        )
        await phoneSession.connect(explicitHost: "192.168.8.160", explicitPort: 8443)

        let takeUUID = UUID()
        phoneTransport.sendStatus(recording: true, takeID: takeUUID, elapsedSec: 1)

        let baseTime = Date(timeIntervalSince1970: 1_750_005_000)
        let clock = TakeCoordClock(baseTime)
        let sidecars = TakeCoordSwitchableSidecarStore(baseDirectory: tempDir)
        let harness = makeHarness(
            kit: ShowKit(cameras: [phoneCam]),
            sessions: { [.phone(phoneSession)] },
            clock: clock,
            sidecarStore: sidecars
        )
        let coord = harness.coordinator

        // Before starting a take, phone is NOT a bound participant and context omits unreserved takeNumber.
        #expect(!coord.isPhoneBoundParticipantInActiveTake(phoneSession))
        let preTakeContext = coord.makePhoneTakeContext(for: phoneCam)
        #expect(preTakeContext.takeNumber == nil)

        // Start take including the phone camera.
        coord.beginOrExtendTakeSidecar(confirmedStartIDs: [phoneCam.id], anchoredStartUTC: baseTime)
        #expect(coord.isPhoneBoundParticipantInActiveTake(phoneSession))

        // Add a live cue marker -> triggers reconnect reconciliation payload with 1 cue.
        clock.now = baseTime.addingTimeInterval(5)
        let markerOutcome = try #require(coord.addCueMarkerWithOutcome(type: .highlight, label: "Solo"))
        #expect(markerOutcome.persisted)

        let reconciled = try #require(coord.reconnectTakeReconciliation(for: phoneSession, liveTakeID: takeUUID))
        #expect(reconciled.0.takeNumber == 1)
        #expect(reconciled.0.cameraNickname == "Stage iPhone")
        #expect(reconciled.1.count == 1)
        #expect(reconciled.1[0].label == "Solo")

        // Mismatched phone takeID (phone restarted locally offline) MUST be rejected.
        let mismatched = coord.reconnectTakeReconciliation(for: phoneSession, liveTakeID: UUID())
        #expect(mismatched == nil)

        // Allow async relay Task to dispatch to handle.
        try await Task.sleep(for: .milliseconds(25))
        let sentLiveCue = phoneTransport.handle?.sentCommands.contains(where: { cmd in
            if case .recordCue = cmd { return true }
            return false
        }) ?? false
        #expect(sentLiveCue)
    }
}
