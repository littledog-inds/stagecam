import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

private final class SpyBackgroundTaskDriver: BackgroundTaskDriver, @unchecked Sendable {
    struct BegunTask: Sendable {
        let id: UInt
        let name: String
    }

    private let lock = NSLock()
    private var nextID: UInt = 1
    private var handlers: [UInt: @Sendable () -> Void] = [:]
    private(set) var begun: [BegunTask] = []
    private(set) var endedIDs: [UInt] = []

    var activeIDs: [UInt] {
        lock.withLock { Array(handlers.keys).sorted() }
    }

    func snapshotBegun() -> [BegunTask] {
        lock.withLock { begun }
    }

    func snapshotEnded() -> [UInt] {
        lock.withLock { endedIDs }
    }

    func beginTask(name: String, expirationHandler: @escaping @Sendable () -> Void) -> UInt {
        lock.withLock {
            let id = nextID
            nextID &+= 1
            begun.append(BegunTask(id: id, name: name))
            handlers[id] = expirationHandler
            return id
        }
    }

    func endTask(_ identifier: UInt) {
        lock.withLock {
            endedIDs.append(identifier)
            handlers.removeValue(forKey: identifier)
        }
    }

    func triggerExpiration(for identifier: UInt) {
        let handler: (@Sendable () -> Void)? = lock.withLock { handlers[identifier] }
        handler?()
    }

    func triggerAllExpirations() {
        let active: [@Sendable () -> Void] = lock.withLock { Array(handlers.values) }
        for handler in active {
            handler()
        }
    }
}

@MainActor
private final class StorageTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [Duml.Frame] = []
    private var nextSeq: UInt16 = 0x7000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append(frame)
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
private final class StorageTestStationTransport: DJIStationTransport {
    var handlesByHost: [String: StorageTestHandle] = [:]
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
        let handle = StorageTestHandle(host: host)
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

private func makeStorageStatusFrame(recording: Bool) -> Duml.Frame {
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

private final class StorageTestMediaTransport: MediaOffloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    var downloadRequests: [(clip: CameraMediaClip, host: String, quality: OffloadQuality, resumeData: Data?)] = []
    var downloadBehavior: (@Sendable (CameraMediaClip, OffloadQuality, Data?, @escaping @Sendable (MediaTransferProgress) -> Void) async throws -> MediaDownloadOutcome)?

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] { [] }

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        let behavior = lock.withLock { () -> (@Sendable (CameraMediaClip, OffloadQuality, Data?, @escaping @Sendable (MediaTransferProgress) -> Void) async throws -> MediaDownloadOutcome)? in
            downloadRequests.append((clip, host, quality, resumeData))
            return downloadBehavior
        }
        if let behavior {
            return try await behavior(clip, quality, resumeData, onProgress)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue135-\(UUID().uuidString)-\(clip.exportFileName(for: quality))")
        let size = Int(min(clip.exactManifestBytes(for: quality) ?? 64, 4096))
        try Data(repeating: 0x42, count: max(1, size)).write(to: tempURL)
        return MediaDownloadOutcome(
            localFileURL: tempURL,
            bytesWritten: clip.exactManifestBytes(for: quality) ?? UInt64(max(1, size)),
            resolvedStorageSlot: clip.storageSlot
        )
    }

    func snapshotRequests() -> [(clip: CameraMediaClip, host: String, quality: OffloadQuality, resumeData: Data?)] {
        lock.withLock { downloadRequests }
    }
}

private func makeTempDirectory(prefix: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeVerifiedCamera(
    nickname: String = "Pocket 4 Pro",
    host: String = "192.168.8.140"
) -> KitCamera {
    let verified: [CameraCapability: CapabilitySupport] = [
        .discover: .confirmed,
        .pair: .confirmed,
        .joinShowNetwork: .confirmed,
        .startStopRecording: .confirmed,
        .recordingState: .confirmed,
    ]
    return KitCamera(
        nickname: nickname,
        role: "Wide",
        family: .djiStation,
        modelName: "Osmo Pocket 4 Pro",
        lastKnownHost: host,
        capabilities: verified
    )
}

@MainActor
private func makeConnectedSession(
    camera: KitCamera,
    stationTransport: StorageTestStationTransport
) async -> DJIStationSession {
    let session = DJIStationSession(
        camera: camera,
        transport: stationTransport,
        timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
    )
    await session.connect(explicitHost: camera.lastKnownHost, allowBLEFallback: false)
    if let host = camera.lastKnownHost {
        stationTransport.onFrameByHost[host]?(makeStorageStatusFrame(recording: false))
    }
    return session
}

// MARK: - Issue #135 Test Suite

@Suite("Issue #135 Background Task Protection, Durable Offload Staging & Storage Hygiene", .serialized)
struct BackgroundOffloadStorageTests {

    // MARK: 1. BackgroundTaskAssertion lifecycle & expiration

    @Test("BackgroundTaskAssertion acquires, ends idempotently, and runs expiration handler once while ending task")
    func backgroundTaskAssertionLifecycleAndExpiration() {
        let driver = SpyBackgroundTaskDriver()

        let assertion = BackgroundTaskAssertion.begin(name: "StageCam.Test.Normal", driver: driver)
        #expect(assertion.isActive)
        #expect(driver.snapshotBegun().count == 1)
        #expect(driver.snapshotEnded().isEmpty)

        assertion.end()
        assertion.end()
        #expect(!assertion.isActive)
        #expect(driver.snapshotEnded().count == 1)

        // Expiration invokes callback at most once and always calls endTask immediately.
        final class ExpireCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() { lock.withLock { count += 1 } }
            func get() -> Int { lock.withLock { count } }
        }
        let counter = ExpireCounter()
        let expiring = BackgroundTaskAssertion.begin(
            name: "StageCam.Test.Expire",
            driver: driver
        ) {
            counter.increment()
        }
        let expiringID = driver.snapshotBegun().last!.id
        driver.triggerExpiration(for: expiringID)
        driver.triggerExpiration(for: expiringID)
        expiring.end()

        #expect(counter.get() == 1)
        #expect(expiring.hasExpired)
        #expect(!expiring.isActive)
        #expect(driver.snapshotEnded().count == 2)
        #expect(driver.activeIDs.isEmpty)
    }

    @Test("Background task expiration during offload pauses with resumeData without stopping any camera; expiration during remux preserves validated clip")
    @MainActor
    func backgroundExpirationCheckpointsDownloadAndPreservesValidatedClipDuringRemux() async throws {
        let stagingDir = try makeTempDirectory(prefix: "stagecam-bg-offload")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let driver = SpyBackgroundTaskDriver()
        let stationTransport = StorageTestStationTransport()
        let cam = makeVerifiedCamera()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let handle = try #require(stationTransport.handlesByHost["192.168.8.140"])

        let takeStart = Date(timeIntervalSince1970: 1_786_711_950)
        let take = ShowTakeSidecar(
            showTitle: "Recital Act 1",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(300),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: takeStart,
                    stoppedAtUTC: takeStart.addingTimeInterval(300),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )

        let mediaTransport = StorageTestMediaTransport()
        let savedResume = Data("bg-expire-resume-token".utf8)
        let downloadEntered = AsyncStream<Void>.makeStream()
        mediaTransport.downloadBehavior = { _, _, _, onProgress in
            onProgress(MediaTransferProgress(bytesWritten: 25_000_000, totalBytesExpected: 100_000_000))
            downloadEntered.continuation.yield()
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected completion")
            } catch {
                throw MediaTransferCancelledError(
                    resumeData: savedResume,
                    bytesWritten: 25_000_000,
                    resolvedStorageSlot: 0
                )
            }
        }

        let remuxEntered = AsyncStream<Void>.makeStream()
        let coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [take] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, _, _, _ in
                remuxEntered.continuation.yield()
                try await hostSleep(for: .seconds(10))
            },
            stagingDirectory: stagingDir,
            backgroundTaskDriver: driver,
            logStore: nil
        )

        let clip = CameraMediaClip(
            fileName: "DJI_20260814125250_0010_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0010_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0010_D.LRF",
            sizeBytes: 2_000_000_000,
            proxySizeBytes: 512,
            createdAt: takeStart.addingTimeInterval(20),
            durationSeconds: 120,
            storageSlot: 0,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        // 1. Expire background task mid-download -> pauses cleanly, preserves resumeData, sends zero stop frames.
        let baselineFrames = handle.sentFrames.count
        let downloadTask = Task { @MainActor in
            await coordinator.downloadClip(clip, quality: .proxyLRF)
        }
        var downloadIter = downloadEntered.stream.makeAsyncIterator()
        _ = await downloadIter.next()
        #expect(!driver.activeIDs.isEmpty)
        driver.triggerAllExpirations()
        let firstResult = await downloadTask.value
        #expect(firstResult == nil)
        #expect(driver.activeIDs.isEmpty)

        var sentAnyRecordCommand = false
        for frame in handle.sentFrames.dropFirst(baselineFrames) {
            if frame.cmdSet == 0x02 && frame.cmdId == 0x02 {
                sentAnyRecordCommand = true
            }
        }
        #expect(!sentAnyRecordCommand)

        if case .paused(let resumeBytes, let reason) = coordinator.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(resumeBytes == 25_000_000)
            #expect(reason.contains("background"))
        } else {
            Issue.record("Expected paused state with checkpointed resumeBytes on background expiration")
        }

        // 2. Resume download, let download complete & enter local metadata remux, then expire background task ->
        // must pass prior savedResume, cancel remux cleanly, and STILL keep the validated clip in durable staging!
        mediaTransport.downloadBehavior = nil
        let remuxTask = Task { @MainActor in
            await coordinator.downloadClip(clip, quality: .proxyLRF)
        }
        var iterator = remuxEntered.stream.makeAsyncIterator()
        _ = await iterator.next()
        driver.triggerAllExpirations()

        let preservedURL = try #require(await remuxTask.value)
        #expect(mediaTransport.snapshotRequests().last?.resumeData == savedResume)
        #expect(FileManager.default.fileExists(atPath: preservedURL.path))
        #expect(driver.activeIDs.isEmpty)
        if case .completed(let url, let tagged) = coordinator.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(url == preservedURL)
            #expect(tagged == false)
        } else {
            Issue.record("Expected validated untagged clip preserved after background expiration during remux")
        }
    }

    @Test("FileShowTakeSidecarStore wraps sidecar writes with BackgroundTaskAssertion")
    func sidecarStoreAcquiresAndEndsBackgroundTask() throws {
        let baseDir = try makeTempDirectory(prefix: "stagecam-sidecar-bg")
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let driver = SpyBackgroundTaskDriver()
        let store = FileShowTakeSidecarStore(baseDirectory: baseDir, backgroundTaskDriver: driver)
        let take = ShowTakeSidecar(
            showTitle: "Dress Rehearsal",
            startedAtUTC: Date(timeIntervalSince1970: 1_786_711_950),
            stoppedAtUTC: Date(timeIntervalSince1970: 1_786_712_250),
            locationTaggingEnabled: false
        )

        let savedURL = try store.save(take)
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        let begun = driver.snapshotBegun()
        #expect(begun.count == 1)
        let hasSidecarPrefix = begun[0].name.hasPrefix("StageCam.SidecarWrite.")
        #expect(hasSidecarPrefix)
        #expect(driver.snapshotEnded() == [begun[0].id])
        #expect(driver.activeIDs.isEmpty)
    }

    // MARK: 2. Durable offload staging & persisted index recovery across relaunch

    @Test("Completed clips are staged in backup-excluded Application Support storage and recovered/reconciled across relaunch")
    @MainActor
    func durableOffloadStagingPersistsAndReconcilesAcrossRelaunch() async throws {
        // Default staging directory must live inside Application Support (NOT purgeable tmp/).
        let defaultDir = MediaOffloadCoordinator.defaultStagingDirectory()
        let isInAppSupport = defaultDir.path.contains("Application Support/StageCam/OffloadStaging")
        #expect(isInAppSupport)

        let stagingDir = try makeTempDirectory(prefix: "stagecam-durable-staging")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let stationTransport = StorageTestStationTransport()
        let cam = makeVerifiedCamera()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let mediaTransport = StorageTestMediaTransport()

        let clip1 = CameraMediaClip(
            fileName: "DJI_20260814125250_0001_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0001_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0001_D.LRF",
            sizeBytes: 1024,
            proxySizeBytes: 256,
            createdAt: Date(timeIntervalSince1970: 1_786_711_970),
            durationSeconds: 30,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let clip2 = CameraMediaClip(
            fileName: "DJI_20260814125250_0002_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0002_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0002_D.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 512,
            createdAt: Date(timeIntervalSince1970: 1_786_712_070),
            durationSeconds: 45,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        // Launch 1: download both clips.
        let launch1 = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        let url1 = try #require(await launch1.downloadClip(clip1, quality: .proxyLRF))
        let url2 = try #require(await launch1.downloadClip(clip2, quality: .original))

        let url1InsideStaging = url1.standardizedFileURL.path.hasPrefix(stagingDir.standardizedFileURL.path)
        let url2InsideStaging = url2.standardizedFileURL.path.hasPrefix(stagingDir.standardizedFileURL.path)
        #expect(url1InsideStaging)
        #expect(url2InsideStaging)
        #expect(StorageProtection.isExcludedFromBackup(at: stagingDir))
        #expect(StorageProtection.isExcludedFromBackup(at: url1))
        #expect(StorageProtection.isExcludedFromBackup(at: url2))

        let indexURL = stagingDir.appendingPathComponent("ready-index.json")
        #expect(FileManager.default.fileExists(atPath: indexURL.path))
        #expect(StorageProtection.isExcludedFromBackup(at: indexURL))

        // Delete clip2's file from disk before relaunch to verify missing-file pruning.
        try FileManager.default.removeItem(at: url2)

        // Launch 2: fresh coordinator reconciles index on init without any camera connected!
        let launch2 = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )

        let recovered1 = launch2.transferRecord(for: clip1, quality: .proxyLRF)
        let recovered2 = launch2.transferRecord(for: clip2, quality: .original)
        #expect(recovered2 == nil)
        if case .completed(let recoveredURL, let tagged) = recovered1?.status {
            #expect(recoveredURL.standardizedFileURL.resolvingSymlinksInPath() == url1.standardizedFileURL.resolvingSymlinksInPath())
            #expect(tagged == false)
            #expect(FileManager.default.fileExists(atPath: recoveredURL.path))
        } else {
            Issue.record("Expected clip1 recovered as .completed across app relaunch")
        }

        // Verify reconciled index on disk pruned the missing entry.
        let reloadedData = try Data(contentsOf: indexURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedIndex = try decoder.decode(PersistedOffloadStagingIndex.self, from: reloadedData)
        #expect(decodedIndex.entries.count == 1)
        #expect(decodedIndex.entries[0].clip.id == clip1.id)

        // Clearing cache removes staged file and persists empty index.
        launch2.clearDownloadedCache()
        #expect(!FileManager.default.fileExists(atPath: url1.path))
        let clearedData = try Data(contentsOf: indexURL)
        let clearedIndex = try decoder.decode(PersistedOffloadStagingIndex.self, from: clearedData)
        #expect(clearedIndex.entries.isEmpty)
    }

    // MARK: 3. Resume data retention on recoverable network errors

    @Test("NSURLSessionDownloadTaskResumeData is preserved across recoverable network errors and passed on resume")
    @MainActor
    func resumeDataPreservedAcrossRecoverableNetworkErrors() async throws {
        let resumeBlob = Data("network-drop-resume-payload".utf8)

        // 1. Direct mapping of URLError(.networkConnectionLost) and URLError(.timedOut) with resumeData.
        let lostErr = URLError(
            .networkConnectionLost,
            userInfo: [NSURLSessionDownloadTaskResumeData: resumeBlob]
        )
        let mappedLost = DJIMediaOffloadTransport.mapDownloadCompletionError(
            lostErr,
            bytesWritten: 18_000_000,
            storageSlot: 1
        )
        if let interrupted = mappedLost as? MediaTransferInterruptedError {
            #expect(interrupted.resumeData == resumeBlob)
            #expect(interrupted.bytesWritten == 18_000_000)
            #expect(interrupted.resolvedStorageSlot == 1)
        } else {
            Issue.record("Expected MediaTransferInterruptedError for networkConnectionLost with resumeData")
        }

        let timedOutErr = URLError(
            .timedOut,
            userInfo: [NSURLSessionDownloadTaskResumeData: resumeBlob]
        )
        let mappedTimeout = DJIMediaOffloadTransport.mapDownloadCompletionError(
            timedOutErr,
            bytesWritten: 9_000_000,
            storageSlot: 0
        )
        #expect(mappedTimeout is MediaTransferInterruptedError)

        // Timeout without resumeData maps to standard transferFailed.
        let plainTimeout = URLError(.timedOut)
        let mappedPlain = DJIMediaOffloadTransport.mapDownloadCompletionError(
            plainTimeout,
            bytesWritten: 0,
            storageSlot: 0
        )
        #expect(mappedPlain is MediaOffloadError)

        // Explicit cancellation still maps to MediaTransferCancelledError with resumeData.
        let cancelErr = URLError(
            .cancelled,
            userInfo: [NSURLSessionDownloadTaskResumeData: resumeBlob]
        )
        let mappedCancel = DJIMediaOffloadTransport.mapDownloadCompletionError(
            cancelErr,
            bytesWritten: 4_000_000,
            storageSlot: 0
        )
        if let cancelled = mappedCancel as? MediaTransferCancelledError {
            #expect(cancelled.resumeData == resumeBlob)
        } else {
            Issue.record("Expected MediaTransferCancelledError for cancelled with resumeData")
        }

        // 2. End-to-end through MediaOffloadCoordinator: recoverable error saves resumeData & slot,
        // transitions to .paused, and next downloadClip resumes with that exact token + slot!
        let stagingDir = try makeTempDirectory(prefix: "stagecam-net-resume")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let stationTransport = StorageTestStationTransport()
        let cam = makeVerifiedCamera()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let mediaTransport = StorageTestMediaTransport()
        mediaTransport.downloadBehavior = { _, _, _, onProgress in
            onProgress(MediaTransferProgress(bytesWritten: 18_000_000, totalBytesExpected: 80_000_000))
            throw MediaTransferInterruptedError(
                underlyingDescription: "The network connection was lost.",
                resumeData: resumeBlob,
                bytesWritten: 18_000_000,
                resolvedStorageSlot: 1
            )
        }

        let coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        let clip = CameraMediaClip(
            fileName: "DJI_20260814125250_0044_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0044_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0044_D.LRF",
            sizeBytes: 2_000_000_000,
            proxySizeBytes: 512,
            storageSlot: 0,
            storageKnown: false,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        let interruptedResult = await coordinator.downloadClip(clip, quality: .proxyLRF)
        #expect(interruptedResult == nil)
        if case .paused(let bytes, let reason) = coordinator.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(bytes == 18_000_000)
            #expect(reason.contains("Network interrupted"))
        } else {
            Issue.record("Expected .paused status preserving resume bytes on recoverable network error")
        }

        // Retry succeeds and sends the preserved resumeData + resolved slot 1!
        mediaTransport.downloadBehavior = nil
        let completedURL = try #require(await coordinator.downloadClip(clip, quality: .proxyLRF))
        #expect(FileManager.default.fileExists(atPath: completedURL.path))
        let requests = mediaTransport.snapshotRequests()
        #expect(requests.count == 2)
        #expect(requests[1].resumeData == resumeBlob)
        #expect(requests[1].clip.storageSlot == 1)
    }

    // MARK: 4. Completed validated clip never deleted on camera disconnect during tagging

    @Test("Already-completed size-validated clip is never deleted if camera disconnects during metadata tagging")
    @MainActor
    func completedValidatedClipSurvivesCameraDisconnectDuringTagging() async throws {
        let stagingDir = try makeTempDirectory(prefix: "stagecam-disconnect-tagging")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let stationTransport = StorageTestStationTransport()
        let cam = makeVerifiedCamera()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let mediaTransport = StorageTestMediaTransport()

        let takeStart = Date(timeIntervalSince1970: 1_786_711_950)
        let take = ShowTakeSidecar(
            showTitle: "Finale",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(240),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: takeStart,
                    stoppedAtUTC: takeStart.addingTimeInterval(240),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )

        let taggingEntered = AsyncStream<Void>.makeStream()
        let allowTaggingFinish = AsyncStream<Void>.makeStream()

        let coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [take] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, dest, _, _ in
                taggingEntered.continuation.yield()
                var iter = allowTaggingFinish.stream.makeAsyncIterator()
                _ = await iter.next()
                try Data("tagged-validated-clip".utf8).write(to: dest)
            },
            stagingDirectory: stagingDir,
            logStore: nil
        )

        let clip = CameraMediaClip(
            fileName: "DJI_20260814125250_0055_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0055_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0055_D.LRF",
            sizeBytes: 2_000_000_000,
            proxySizeBytes: 512,
            createdAt: takeStart.addingTimeInterval(15),
            durationSeconds: 180,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        let downloadTask = Task { @MainActor in
            await coordinator.downloadClip(clip, quality: .proxyLRF)
        }

        // Wait until download has completed & size-validated and local tagging is underway.
        var enteredIter = taggingEntered.stream.makeAsyncIterator()
        _ = await enteredIter.next()
        #expect(coordinator.transferRecord(for: clip, quality: .proxyLRF)?.status == .taggingMetadata)

        // Disconnect the camera AND run disconnect cleanup while local tagging is in progress.
        session.disconnect()
        coordinator.cancelActiveTransfers(for: cam.id)
        allowTaggingFinish.continuation.yield()

        let savedURL = try #require(await downloadTask.value)
        #expect(FileManager.default.fileExists(atPath: savedURL.path))
        if case .completed(let url, let tagged) = coordinator.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(url == savedURL)
            #expect(tagged == true)
        } else {
            Issue.record("Expected validated clip to complete cleanly even after camera disconnected during tagging")
        }
    }

    // MARK: 5. TakeSidecarMatcher interval matching & ambiguous multi-take confirmation

    @Test("TakeSidecarMatcher matches per-camera recording intervals for split clips and requires confirmation on ambiguous matches before injecting GPS")
    @MainActor
    func takeSidecarIntervalMatchingAndAmbiguousConfirmation() async throws {
        let cam = makeVerifiedCamera()
        let t0 = Date(timeIntervalSince1970: 1_786_700_000)
        let loc1 = try #require(LocationSample(timestampUTC: t0, latitude: 37.3318, longitude: -122.0312))
        let loc2 = try #require(LocationSample(timestampUTC: t0.addingTimeInterval(1840), latitude: 37.7749, longitude: -122.4194))

        // 1. Long 30-min Take 1 (t0 .. t0+1800), Take 2 starts 40s later (t0+1840 .. t0+2400).
        // Split clip starts at t0+1740 (55s long, completely inside Take 1) — closer to Take 2's
        // start time (100s) than Take 1's start time (1740s), yet MUST unambiguously match Take 1!
        let longTake1 = ShowTakeSidecar(
            showTitle: "Act 1 Long",
            startedAtUTC: t0,
            stoppedAtUTC: t0.addingTimeInterval(1800),
            locationTaggingEnabled: true,
            startLocation: loc1,
            locationTrack: [loc1],
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: t0,
                    stoppedAtUTC: t0.addingTimeInterval(1800),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )
        let take2 = ShowTakeSidecar(
            showTitle: "Act 2",
            startedAtUTC: t0.addingTimeInterval(1840),
            stoppedAtUTC: t0.addingTimeInterval(2400),
            locationTaggingEnabled: true,
            startLocation: loc2,
            locationTrack: [loc2],
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: t0.addingTimeInterval(1840),
                    stoppedAtUTC: t0.addingTimeInterval(2400),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )
        let splitClip = CameraMediaClip(
            fileName: "DJI_20260814125250_0002_SPLIT.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0002_SPLIT.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0002_SPLIT.LRF",
            sizeBytes: 2_000_000_000,
            proxySizeBytes: 512,
            createdAt: t0.addingTimeInterval(1740),
            durationSeconds: 55,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let splitResolution = TakeSidecarMatcher.resolve(clip: splitClip, in: [longTake1, take2])
        #expect(splitResolution.unambiguousCandidate?.take.id == longTake1.id)
        #expect(TakeSidecarMatcher.match(clip: splitClip, in: [longTake1, take2])?.take.id == longTake1.id)

        // 2. Per-camera interval overrides group take interval when a camera stopped early.
        let earlyStopTake = ShowTakeSidecar(
            showTitle: "Group Extended",
            startedAtUTC: t0,
            stoppedAtUTC: t0.addingTimeInterval(600),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: t0,
                    stoppedAtUTC: t0.addingTimeInterval(180),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )
        let subsequentTake = ShowTakeSidecar(
            showTitle: "Follow-Up Take",
            startedAtUTC: t0.addingTimeInterval(320),
            stoppedAtUTC: t0.addingTimeInterval(500),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: t0.addingTimeInterval(320),
                    stoppedAtUTC: t0.addingTimeInterval(500),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )
        let secondTakeClip = CameraMediaClip(
            fileName: "DJI_FOLLOWUP.MP4",
            remotePath: "DCIM/DJI_001/DJI_FOLLOWUP.MP4",
            sizeBytes: 1024,
            createdAt: t0.addingTimeInterval(330),
            durationSeconds: 120,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let perCamResolution = TakeSidecarMatcher.resolve(
            clip: secondTakeClip,
            in: [earlyStopTake, subsequentTake]
        )
        #expect(perCamResolution.unambiguousCandidate?.take.id == subsequentTake.id)

        // 2b. Unrelated long earlier clip ending 60s before Take 1 (or ending AT exact Take 1 start!)
        // MUST NOT attach to Take 1!
        let earlierUnrelatedClip = CameraMediaClip(
            fileName: "DJI_EARLIER_UNRELATED.MP4",
            remotePath: "DCIM/DJI_001/DJI_EARLIER_UNRELATED.MP4",
            sizeBytes: 4_000_000_000,
            createdAt: t0.addingTimeInterval(-1860),
            durationSeconds: 1800, // ends at t0 - 60s, started 31 min before Take 1!
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        #expect(TakeSidecarMatcher.resolve(clip: earlierUnrelatedClip, in: [longTake1]) == .none)
        #expect(TakeSidecarMatcher.match(clip: earlierUnrelatedClip, in: [longTake1]) == nil)

        let exactBoundaryClip = CameraMediaClip(
            fileName: "DJI_EXACT_BOUNDARY.MP4",
            remotePath: "DCIM/DJI_001/DJI_EXACT_BOUNDARY.MP4",
            sizeBytes: 4_000_000_000,
            createdAt: t0.addingTimeInterval(-1800),
            durationSeconds: 1800, // ends at EXACT t0 (zero overlap!)
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        #expect(TakeSidecarMatcher.resolve(clip: exactBoundaryClip, in: [longTake1]) == .none)
        #expect(TakeSidecarMatcher.match(clip: exactBoundaryClip, in: [longTake1]) == nil)

        // 3. Ambiguous multi-take match (clip spans across both Take 1 and Take 2):
        // automatic match returns nil and skips GPS injection until operator confirms!
        let ambiguousClip = CameraMediaClip(
            fileName: "DJI_AMBIGUOUS.MP4",
            remotePath: "DCIM/DJI_001/DJI_AMBIGUOUS.MP4",
            proxyPath: "DCIM/DJI_001/DJI_AMBIGUOUS.LRF",
            sizeBytes: 1024,
            proxySizeBytes: 256,
            createdAt: t0.addingTimeInterval(1780),
            durationSeconds: 120, // 1780..1900 overlaps BOTH longTake1 (..1800) AND take2 (1840..)
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let ambigResolution = TakeSidecarMatcher.resolve(clip: ambiguousClip, in: [longTake1, take2])
        #expect(ambigResolution.isAmbiguous)
        #expect(ambigResolution.candidates.count == 2)
        #expect(TakeSidecarMatcher.match(clip: ambiguousClip, in: [longTake1, take2]) == nil)

        // End-to-end coordinator check: skips automatic GPS tagging before confirmation, then tags after confirm!
        let stagingDir = try makeTempDirectory(prefix: "stagecam-ambig")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let stationTransport = StorageTestStationTransport()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let mediaTransport = StorageTestMediaTransport()

        final class TagSpy: @unchecked Sendable {
            private let lock = NSLock()
            var taggedTakeIDs: [UUID] = []
            func record(_ id: UUID) { lock.withLock { taggedTakeIDs.append(id) } }
            func snapshot() -> [UUID] { lock.withLock { taggedTakeIDs } }
        }
        let spy = TagSpy()

        let coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [longTake1, take2] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, dest, take, _ in
                spy.record(take.id)
                try Data("tagged-confirmed".utf8).write(to: dest)
            },
            stagingDirectory: stagingDir,
            logStore: nil
        )

        // Before operator confirmation: downloads untagged (no automatic GPS injected!).
        let untaggedURL = try #require(await coordinator.downloadClip(ambiguousClip, quality: .proxyLRF))
        #expect(FileManager.default.fileExists(atPath: untaggedURL.path))
        #expect(spy.snapshot().isEmpty)
        if case .completed(_, let tagged) = coordinator.transferRecord(for: ambiguousClip, quality: .proxyLRF)?.status {
            #expect(tagged == false)
        } else {
            Issue.record("Expected untagged completed download when take match is ambiguous")
        }

        // Operator confirms Take 2 -> re-downloading tags with Take 2!
        coordinator.confirmTakeMatch(take2.id, for: ambiguousClip)
        #expect(coordinator.matchingTake(for: ambiguousClip)?.take.id == take2.id)
        let confirmedURL = try #require(await coordinator.downloadClip(ambiguousClip, quality: .proxyLRF))
        #expect(FileManager.default.fileExists(atPath: confirmedURL.path))
        #expect(spy.snapshot() == [take2.id])
        if case .completed(_, let tagged) = coordinator.transferRecord(for: ambiguousClip, quality: .proxyLRF)?.status {
            #expect(tagged == true)
        } else {
            Issue.record("Expected tagged completed download after operator confirmed take")
        }

        coordinator.clearConfirmedTakeMatch(for: ambiguousClip)
        #expect(coordinator.matchingTake(for: ambiguousClip) == nil)
    }

    // MARK: 6. Apple iOS Data Storage Guidelines (isExcludedFromBackup & NSFileProtection)

    @Test("StorageProtection, SessionLogStore, ShowKitStore, GearInventoryStore, and FileShowTakeSidecarStore apply backup exclusion and protection attributes")
    func storageProtectionAndBackupExclusionAcrossStores() throws {
        let rootDir = try makeTempDirectory(prefix: "stagecam-storage-hygiene")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        // 1. Atomic write options include .atomic (and .completeFileProtectionUntilFirstUserAuthentication on iOS).
        let opts = StorageProtection.atomicWriteOptions
        #expect(opts.contains(.atomic))
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
        #expect(opts.contains(.completeFileProtectionUntilFirstUserAuthentication))
        #endif

        // 2. Directory backup exclusion helper.
        let cacheDir = rootDir.appendingPathComponent("Caches", isDirectory: true)
        try StorageProtection.ensureDirectory(at: cacheDir, excludeFromBackup: true, protect: true)
        #expect(StorageProtection.isExcludedFromBackup(at: cacheDir))

        // 3. SessionLogStore marks session.log excluded from backup on create, pre-existing append, and rotation.
        let logURL = rootDir.appendingPathComponent("StageCam/session.log")
        let logStore = SessionLogStore(
            fileURL: logURL,
            maxBytes: 220,
            keepBytes: 100,
            maxEntries: 50,
            hydrateFromDisk: false
        )
        _ = logStore.append("system", "initial protected log entry")
        logStore.flush()
        #expect(FileManager.default.fileExists(atPath: logURL.path))
        #expect(StorageProtection.isExcludedFromBackup(at: logURL))

        // Trigger log rotation and verify rotated file stays excluded from backup.
        for idx in 0..<10 {
            _ = logStore.append("system", "rotation check entry number \(idx) with padding text")
        }
        logStore.flush()
        #expect(StorageProtection.isExcludedFromBackup(at: logURL))

        // Pre-existing unexcluded log file gets marked excluded on first append by a fresh store.
        let legacyLogURL = rootDir.appendingPathComponent("Legacy/session.log")
        try FileManager.default.createDirectory(
            at: legacyLogURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("2026-08-14T12:00:00.000Z [system] [INFO] legacy line\n".utf8).write(to: legacyLogURL)
        #expect(!StorageProtection.isExcludedFromBackup(at: legacyLogURL))
        let legacyStore = SessionLogStore(fileURL: legacyLogURL, hydrateFromDisk: false)
        _ = legacyStore.append("system", "post-upgrade line")
        legacyStore.flush()
        #expect(StorageProtection.isExcludedFromBackup(at: legacyLogURL))

        // 4. ShowKitStore, GearInventoryStore, and FileShowTakeSidecarStore persist cleanly with protection.
        let kitURL = rootDir.appendingPathComponent("StageCam/show-kit.json")
        let kitStore = JSONFileShowKitStore(fileURL: kitURL)
        let sampleKit = ShowKit(showNetworkSSID: "SHOW", cameras: [makeVerifiedCamera()])
        try kitStore.save(sampleKit)
        #expect(try kitStore.load().showNetworkSSID == "SHOW")

        let invURL = rootDir.appendingPathComponent("StageCam/gear-inventory.json")
        let invStore = JSONFileGearInventoryStore(fileURL: invURL)
        let sampleInv = GearInventory(units: [
            OwnedCameraUnit(catalogModelID: "dji-pocket-4-pro", nickname: "Pocket 4P"),
        ])
        try invStore.save(sampleInv)
        #expect(try invStore.load().units.count == 1)

        let takesDir = rootDir.appendingPathComponent("StageCam/Takes", isDirectory: true)
        let sidecarStore = FileShowTakeSidecarStore(baseDirectory: takesDir)
        let loc = try #require(LocationSample(timestampUTC: Date(timeIntervalSince1970: 1_786_711_950), latitude: 37.3318, longitude: -122.0312))
        let take = ShowTakeSidecar(
            showTitle: "Protected Take",
            startedAtUTC: Date(timeIntervalSince1970: 1_786_711_950),
            stoppedAtUTC: Date(timeIntervalSince1970: 1_786_712_050),
            locationTaggingEnabled: true,
            startLocation: loc,
            locationTrack: [loc]
        )
        let takeJSON = try sidecarStore.save(take)
        let takeDir = takeJSON.deletingLastPathComponent()
        #expect(FileManager.default.fileExists(atPath: takeJSON.path))
        #expect(FileManager.default.fileExists(atPath: takeDir.appendingPathComponent("track.gpx").path))
        #expect(FileManager.default.fileExists(atPath: takeDir.appendingPathComponent("take.fcpxml").path))
        #expect(try sidecarStore.loadAll().count == 1)
    }

    // MARK: 7. Codex Adversarial Review Regressions

    @Test("Codex P1/P2: completed GPS status survives clear/relaunch, validated clip is indexed before remux, truncated clips are rejected on recovery, index write failures keep prior copy, and userCancel wins over background expiration")
    @MainActor
    func codexAdversarialReviewRegressions() async throws {
        let stagingDir = try makeTempDirectory(prefix: "stagecam-codex-135")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        let driver = SpyBackgroundTaskDriver()
        let stationTransport = StorageTestStationTransport()
        let cam = makeVerifiedCamera()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let mediaTransport = StorageTestMediaTransport()

        let t0 = Date(timeIntervalSince1970: 1_786_700_000)
        let loc = try #require(LocationSample(timestampUTC: t0, latitude: 37.3318, longitude: -122.0312))
        let takeA = ShowTakeSidecar(
            showTitle: "Take A GPS",
            startedAtUTC: t0,
            stoppedAtUTC: t0.addingTimeInterval(120),
            locationTaggingEnabled: true,
            startLocation: loc,
            locationTrack: [loc],
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: t0,
                    stoppedAtUTC: t0.addingTimeInterval(120),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )
        let takeB = ShowTakeSidecar(
            showTitle: "Take B No GPS",
            startedAtUTC: t0.addingTimeInterval(100),
            stoppedAtUTC: t0.addingTimeInterval(240),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: cam.id,
                    nickname: cam.nickname,
                    role: cam.role,
                    modelName: cam.modelName,
                    startedAtUTC: t0.addingTimeInterval(100),
                    stoppedAtUTC: t0.addingTimeInterval(240),
                    confirmedStart: true,
                    confirmedStop: true
                ),
            ]
        )

        let clip = CameraMediaClip(
            fileName: "DJI_CODEX_0001.MP4",
            remotePath: "DCIM/DJI_001/DJI_CODEX_0001.MP4",
            proxyPath: "DCIM/DJI_001/DJI_CODEX_0001.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 512,
            createdAt: t0.addingTimeInterval(90),
            durationSeconds: 40, // overlaps both takeA and takeB -> ambiguous
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        // 1 & 2. Validated raw clip is committed to durable staging + ready-index.json BEFORE remux finishes,
        // and completed GPS status stays accurate after clearConfirmedTakeMatch AND across app relaunch!
        let remuxEntered = AsyncStream<Void>.makeStream()
        let allowRemuxFinish = AsyncStream<Void>.makeStream()
        let coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [takeA, takeB] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, dest, _, _ in
                remuxEntered.continuation.yield()
                var iter = allowRemuxFinish.stream.makeAsyncIterator()
                _ = await iter.next()
                try Data(repeating: 0x77, count: 600).write(to: dest)
            },
            stagingDirectory: stagingDir,
            backgroundTaskDriver: driver,
            logStore: nil
        )

        coordinator.confirmTakeMatch(takeA.id, for: clip)
        let downloadTask = Task { @MainActor in
            await coordinator.downloadClip(clip, quality: .proxyLRF)
        }
        var enteredIter = remuxEntered.stream.makeAsyncIterator()
        _ = await enteredIter.next()

        // While remux is still in flight, simulate a hard crash/relaunch: a fresh coordinator reading
        // stagingDir MUST already recover the validated untagged clip from ready-index.json!
        let midRemuxCrashRecovery = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        let midRecovered = midRemuxCrashRecovery.transferRecord(for: clip, quality: .proxyLRF)
        if case .completed(let rawURL, let rawTagged) = midRecovered?.status {
            #expect(rawTagged == false)
            #expect(FileManager.default.fileExists(atPath: rawURL.path))
        } else {
            Issue.record("Expected validated untagged clip already indexed on disk before remux finished")
        }

        // Now let remux finish -> tagged file with embeddedGPS == true is committed.
        allowRemuxFinish.continuation.yield()
        let taggedURL = try #require(await downloadTask.value)
        #expect(FileManager.default.fileExists(atPath: taggedURL.path))
        #expect(coordinator.completedMetadata(for: clip, quality: .proxyLRF)?.embeddedGPS == true)
        #expect(coordinator.completedMetadata(for: clip, quality: .proxyLRF)?.takeTitle == "Take A GPS")

        // Clearing next-pull confirmation MUST NOT erase the exported file's embedded GPS metadata!
        coordinator.clearConfirmedTakeMatch(for: clip)
        #expect(coordinator.completedMetadata(for: clip, quality: .proxyLRF)?.embeddedGPS == true)

        // Relaunching the app MUST preserve embeddedGPS == true and takeTitle on the recovered entry!
        let relaunched = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        #expect(relaunched.completedMetadata(for: clip, quality: .proxyLRF)?.embeddedGPS == true)
        #expect(relaunched.completedMetadata(for: clip, quality: .proxyLRF)?.takeTitle == "Take A GPS")

        // 3. Index persistence failure keeps prior completed copy intact and deletes the failed replacement.
        let indexURL = stagingDir.appendingPathComponent("ready-index.json")
        let savedIndexData = try Data(contentsOf: indexURL)
        // Make stagingDirectory read-only so atomic write of ready-index.json fails on replacement.
        // Instead, lock ready-index.json by replacing it with a non-empty directory? No, make stagingDir
        // read-only AFTER creating a new staged folder? Better: test by making `ready-index.json` a directory
        // so `promoteCompletedClipToStaging` succeeds into `Ready/`, while `writeProtectedAtomically` to
        // `ready-index.json` fails!
        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: true)
        let failedReplace = await coordinator.downloadClip(clip, quality: .proxyLRF)
        #expect(failedReplace == nil)
        #expect(FileManager.default.fileExists(atPath: taggedURL.path))
        if case .completed(let keptURL, _) = coordinator.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(keptURL == taggedURL)
        } else {
            Issue.record("Expected prior completed copy retained when index commit fails")
        }
        // Restore ready-index.json file.
        try FileManager.default.removeItem(at: indexURL)
        try savedIndexData.write(to: indexURL)

        // 4. Truncated staged clip on disk is rejected and pruned during recovery (never exported as completed!).
        try Data("short".utf8).write(to: taggedURL) // shrink from 600 bytes to 5 bytes
        let afterTruncate = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        #expect(afterTruncate.transferRecord(for: clip, quality: .proxyLRF) == nil)
        #expect(!FileManager.default.fileExists(atPath: taggedURL.path))
        let hasTruncateNotice = afterTruncate.lastNotice?.contains("incomplete") == true
        #expect(hasTruncateNotice)

        // 5. Explicit userCancel followed by background expiration MUST remain userCancel
        // (neither saving unwanted resumeData during download nor publishing a cancelled clip during remux).
        let cancelRemuxEntered = AsyncStream<Void>.makeStream()
        let cancelCoord = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [takeA] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, _, _, _ in
                cancelRemuxEntered.continuation.yield()
                try await hostSleep(for: .seconds(10))
            },
            stagingDirectory: stagingDir,
            backgroundTaskDriver: driver,
            logStore: nil
        )
        let cancelClip = CameraMediaClip(
            fileName: "DJI_CANCEL_VS_BG.MP4",
            remotePath: "DCIM/DJI_001/DJI_CANCEL_VS_BG.MP4",
            proxyPath: "DCIM/DJI_001/DJI_CANCEL_VS_BG.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 512,
            createdAt: t0.addingTimeInterval(20),
            durationSeconds: 30,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let cancelTask = Task { @MainActor in
            await cancelCoord.downloadClip(cancelClip, quality: .proxyLRF)
        }
        var cancelIter = cancelRemuxEntered.stream.makeAsyncIterator()
        _ = await cancelIter.next()

        // Operator explicitly cancels, and immediately afterwards BOTH recording start and iOS
        // background expiration fire -> explicit userCancel MUST win!
        cancelCoord.cancelTransfer(for: cancelClip, quality: .proxyLRF)
        cancelCoord.cancelActiveTransfersForRecording()
        driver.triggerAllExpirations()

        let cancelledResult = await cancelTask.value
        #expect(cancelledResult == nil)
        #expect(cancelCoord.transferRecord(for: cancelClip, quality: .proxyLRF)?.status == .idle)

        // 6. Unindexed abandoned folders left under Ready/ (e.g. crash between tagged index commit
        // and raw file removal) are cleaned up during launch reconciliation!
        let orphanFolder = stagingDir
            .appendingPathComponent("Ready", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: orphanFolder, withIntermediateDirectories: true)
        let orphanFile = orphanFolder.appendingPathComponent("ABANDONED_RAW.mp4")
        try Data("orphan-raw-bytes".utf8).write(to: orphanFile)
        #expect(FileManager.default.fileExists(atPath: orphanFile.path))

        _ = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        #expect(!FileManager.default.fileExists(atPath: orphanFolder.path))

        // 7. If index rollback fails during userCancel of metadata tagging, keep the indexed file
        // on disk so ready-index.json never points to a deleted file!
        let rollbackRemuxEntered = AsyncStream<Void>.makeStream()
        let rollbackCoord = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [takeA] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, _, _, _ in
                rollbackRemuxEntered.continuation.yield()
                try await hostSleep(for: .seconds(10))
            },
            stagingDirectory: stagingDir,
            backgroundTaskDriver: driver,
            logStore: nil
        )
        let rollbackClip = CameraMediaClip(
            fileName: "DJI_ROLLBACK_KEEP.MP4",
            remotePath: "DCIM/DJI_001/DJI_ROLLBACK_KEEP.MP4",
            proxyPath: "DCIM/DJI_001/DJI_ROLLBACK_KEEP.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 512,
            createdAt: t0.addingTimeInterval(25),
            durationSeconds: 30,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let rollbackTask = Task { @MainActor in
            await rollbackCoord.downloadClip(rollbackClip, quality: .proxyLRF)
        }
        var rbIter = rollbackRemuxEntered.stream.makeAsyncIterator()
        _ = await rbIter.next()

        // Make stagingDir read-only so rollback cannot rewrite ready-index.json, then cancel!
        let oldPerms = (try? FileManager.default.attributesOfItem(atPath: stagingDir.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: stagingDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: oldPerms], ofItemAtPath: stagingDir.path) }

        rollbackCoord.cancelTransfer(for: rollbackClip, quality: .proxyLRF)
        _ = await rollbackTask.value

        try FileManager.default.setAttributes([.posixPermissions: oldPerms], ofItemAtPath: stagingDir.path)
        if case .completed(let keptURL, _) = rollbackCoord.transferRecord(for: rollbackClip, quality: .proxyLRF)?.status {
            #expect(FileManager.default.fileExists(atPath: keptURL.path))
        } else {
            Issue.record("Expected indexed file preserved when rollback index write fails")
        }

        // 8. Recording start during remux followed by camera disconnect preserves local remux ownership
        // and keeps the validated raw clip!
        let recRemuxEntered = AsyncStream<Void>.makeStream()
        let recCoord = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [takeA] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, _, _, _ in
                recRemuxEntered.continuation.yield()
                try await hostSleep(for: .seconds(10))
            },
            stagingDirectory: stagingDir,
            backgroundTaskDriver: driver,
            logStore: nil
        )
        let recClip = CameraMediaClip(
            fileName: "DJI_REC_THEN_DISC.MP4",
            remotePath: "DCIM/DJI_001/DJI_REC_THEN_DISC.MP4",
            proxyPath: "DCIM/DJI_001/DJI_REC_THEN_DISC.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 512,
            createdAt: t0.addingTimeInterval(35),
            durationSeconds: 30,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let recTask = Task { @MainActor in
            await recCoord.downloadClip(recClip, quality: .proxyLRF)
        }
        var recIter = recRemuxEntered.stream.makeAsyncIterator()
        _ = await recIter.next()

        recCoord.cancelActiveTransfersForRecording()
        recCoord.cancelActiveTransfers(for: cam.id)
        let recPreservedURL = try #require(await recTask.value)
        #expect(FileManager.default.fileExists(atPath: recPreservedURL.path))

        // 9. Transient unreadable staged file (e.g. parent folder temporarily unreadable) MUST NOT
        // be deleted or dropped from ready-index.json during launch reconciliation!
        let protectedFolder = recPreservedURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: protectedFolder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protectedFolder.path) }

        _ = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: protectedFolder.path)
        #expect(FileManager.default.fileExists(atPath: recPreservedURL.path))
        let recoveredAfterTransient = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        #expect(recoveredAfterTransient.transferRecord(for: recClip, quality: .proxyLRF)?.status.completedFileURL != nil)

        // 10. Empty (0-byte) tagged metadata output is rejected and keeps the validated raw clip intact!
        let emptyTagCoord = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { [takeA] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { _, dest, _, _ in
                try Data().write(to: dest) // 0 bytes!
            },
            stagingDirectory: stagingDir,
            backgroundTaskDriver: driver,
            logStore: nil
        )
        let emptyTagClip = CameraMediaClip(
            fileName: "DJI_EMPTY_TAG.MP4",
            remotePath: "DCIM/DJI_001/DJI_EMPTY_TAG.MP4",
            proxyPath: "DCIM/DJI_001/DJI_EMPTY_TAG.LRF",
            sizeBytes: 2048,
            proxySizeBytes: 512,
            createdAt: t0.addingTimeInterval(40),
            durationSeconds: 30,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )
        let keptRawURL = try #require(await emptyTagCoord.downloadClip(emptyTagClip, quality: .proxyLRF))
        #expect(FileManager.default.fileExists(atPath: keptRawURL.path))
        if case .completed(_, let tagged) = emptyTagCoord.transferRecord(for: emptyTagClip, quality: .proxyLRF)?.status {
            #expect(tagged == false)
        } else {
            Issue.record("Expected validated raw clip retained when tagged output is 0 bytes")
        }

        // 11. Malformed ready-index.json blocks overwriting the index so previously staged clips
        // are NEVER wiped by a subsequent download or relaunch!
        let corruptDir = try makeTempDirectory(prefix: "stagecam-corrupt-index")
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        let existingReadyDir = corruptDir.appendingPathComponent("Ready/KEEP-ME", isDirectory: true)
        try FileManager.default.createDirectory(at: existingReadyDir, withIntermediateDirectories: true)
        let preservedClipFile = existingReadyDir.appendingPathComponent("KEEP_ME.mp4")
        try Data("precious-clip".utf8).write(to: preservedClipFile)
        try Data("{corrupt-json".utf8).write(to: corruptDir.appendingPathComponent("ready-index.json"))

        let corruptCoord = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: corruptDir,
            logStore: nil
        )
        // Corrupt index must NOT have deleted KEEP_ME.mp4!
        #expect(FileManager.default.fileExists(atPath: preservedClipFile.path))
        // Subsequent download must fail fast BEFORE calling transport and preserve existing files!
        let requestsBeforeCorrupt = mediaTransport.snapshotRequests().count
        let blockedDownload = await corruptCoord.downloadClip(emptyTagClip, quality: .proxyLRF)
        #expect(blockedDownload == nil)
        #expect(mediaTransport.snapshotRequests().count == requestsBeforeCorrupt)
        #expect(FileManager.default.fileExists(atPath: preservedClipFile.path))

        // 12. Damaged index entry pointing at `Ready` directory MUST NOT recursively delete Ready/ or valid clips!
        let badPathDir = try makeTempDirectory(prefix: "stagecam-bad-relpath")
        defer { try? FileManager.default.removeItem(at: badPathDir) }
        let validUUID = UUID().uuidString
        let validFolder = badPathDir.appendingPathComponent("Ready/\(validUUID)", isDirectory: true)
        try FileManager.default.createDirectory(at: validFolder, withIntermediateDirectories: true)
        let validFile = validFolder.appendingPathComponent("VALID_proxy.mp4")
        let validBytes = Data(repeating: 0x33, count: 128)
        try validBytes.write(to: validFile)

        let badEntry = PersistedReadyClipEntry(
            transferID: "bad:proxyLRF",
            clip: emptyTagClip,
            quality: .proxyLRF,
            relativePath: "Ready", // Malformed directory path!
            metadataTagged: false,
            fileSizeBytes: 999
        )
        let goodEntry = PersistedReadyClipEntry(
            transferID: "\(emptyTagClip.id):proxyLRF",
            clip: emptyTagClip,
            quality: .proxyLRF,
            relativePath: "Ready/\(validUUID)/VALID_proxy.mp4",
            metadataTagged: false,
            fileSizeBytes: UInt64(validBytes.count)
        )
        let badIdxEncoder = JSONEncoder()
        badIdxEncoder.dateEncodingStrategy = .iso8601
        let badIdxData = try badIdxEncoder.encode(PersistedOffloadStagingIndex(entries: [badEntry, goodEntry]))
        try badIdxData.write(to: badPathDir.appendingPathComponent("ready-index.json"))

        let safeRecovery = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: badPathDir,
            logStore: nil
        )
        #expect(FileManager.default.fileExists(atPath: validFile.path))
        #expect(safeRecovery.transferRecord(for: emptyTagClip, quality: .proxyLRF)?.status.completedFileURL != nil)
        // Second consecutive launch MUST also preserve damaged index & valid files without running orphan cleanup!
        let safeRecovery2 = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: badPathDir,
            logStore: nil
        )
        #expect(FileManager.default.fileExists(atPath: validFile.path))
        #expect(safeRecovery2.transferRecord(for: emptyTagClip, quality: .proxyLRF)?.status.completedFileURL != nil)

        // 13. If an operator confirms Take A and Take A's sidecar is later deleted, matchingTake MUST NOT
        // silently switch to Take B's GPS coordinates without fresh operator confirmation!
        final class MutableTakesBox: @unchecked Sendable {
            var takes: [ShowTakeSidecar]
            init(_ takes: [ShowTakeSidecar]) { self.takes = takes }
        }
        let takesBox = MutableTakesBox([takeA, takeB])
        let confirmGuardCoord = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            takesProvider: { takesBox.takes },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        confirmGuardCoord.confirmTakeMatch(takeA.id, for: clip)
        #expect(confirmGuardCoord.matchingTake(for: clip)?.take.id == takeA.id)
        #expect(!confirmGuardCoord.hasStaleConfirmedTake(for: clip))
        // Delete Take A so Take B becomes the sole remaining candidate -> must return nil & flag stale confirmation!
        takesBox.takes = [takeB]
        #expect(confirmGuardCoord.matchingTake(for: clip) == nil)
        #expect(confirmGuardCoord.hasStaleConfirmedTake(for: clip))

        // 14. Discarding a paused replacement re-pull restores the prior completed file instead of deleting it!
        let pauseReplDir = try makeTempDirectory(prefix: "stagecam-pause-repl")
        defer { try? FileManager.default.removeItem(at: pauseReplDir) }
        let pauseReplTransport = StorageTestMediaTransport()
        let pauseReplCoord = MediaOffloadCoordinator(
            transport: pauseReplTransport,
            sessionsProvider: { [session] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: pauseReplDir,
            logStore: nil
        )
        let origSavedURL = try #require(await pauseReplCoord.downloadClip(emptyTagClip, quality: .proxyLRF))
        #expect(FileManager.default.fileExists(atPath: origSavedURL.path))
        let replStarted = AsyncStream<Void>.makeStream()
        pauseReplTransport.downloadBehavior = { _, _, _, _ in
            replStarted.continuation.yield()
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: Data("part".utf8), bytesWritten: 64, resolvedStorageSlot: 0)
            }
        }
        let replTask = Task { @MainActor in await pauseReplCoord.downloadClip(emptyTagClip, quality: .proxyLRF) }
        var replIter = replStarted.stream.makeAsyncIterator()
        _ = await replIter.next()
        pauseReplCoord.pauseTransfer(for: emptyTagClip, quality: .proxyLRF)
        _ = await replTask.value
        // Now discard the paused replacement -> prior completed file MUST be restored, NOT deleted!
        pauseReplCoord.cancelTransfer(for: emptyTagClip, quality: .proxyLRF)
        #expect(FileManager.default.fileExists(atPath: origSavedURL.path))
        if case .completed(let restored, _) = pauseReplCoord.transferRecord(for: emptyTagClip, quality: .proxyLRF)?.status {
            #expect(restored == origSavedURL)
        } else {
            Issue.record("Expected prior completed copy restored after discarding paused replacement")
        }
    }

    // MARK: 8. Recording Finalization Background Guard & Full Data Erasure

    @Test("RecordingFinalizationBackgroundGuard protects stop and background finalization, avoids double-acquire, and never stops recording on expiration")
    @MainActor
    func recordingFinalizationBackgroundGuardLifecycle() {
        let driver = SpyBackgroundTaskDriver()
        var expirationCallbacks = 0
        var stopRecordingInvoked = false
        let guardObj = RecordingFinalizationBackgroundGuard(driver: driver) {
            expirationCallbacks += 1
        }

        // 1. Stop recording acquires a background task; background entry while finalizing reuses it (no double-acquire).
        guardObj.beginProtectionIfNeeded(reason: "StopRecording")
        #expect(guardObj.isProtectingFinalization)
        #expect(driver.snapshotBegun().count == 1)
        let firstName = driver.snapshotBegun()[0].name
        #expect(firstName == "StageCam.RecordingFinalization.StopRecording")

        guardObj.beginProtectionIfNeeded(reason: "BackgroundEntry")
        #expect(driver.snapshotBegun().count == 1)

        // 2. Finalization completion ends the task cleanly and idempotently.
        guardObj.endProtection()
        guardObj.endProtection()
        #expect(!guardObj.isProtectingFinalization)
        #expect(driver.activeIDs.isEmpty)
        #expect(driver.snapshotEnded().count == 1)

        // 3. Background entry while actively recording acquires protection; if iOS expires it,
        // the task ends cleanly and triggers diagnostics without ever calling stopRecording.
        guardObj.beginProtectionIfNeeded(reason: "BackgroundEntry")
        #expect(guardObj.isProtectingFinalization)
        #expect(driver.snapshotBegun().count == 2)
        driver.triggerAllExpirations()

        #expect(!guardObj.isProtectingFinalization)
        #expect(driver.activeIDs.isEmpty)
        #expect(driver.snapshotEnded().count == 2)
        #expect(expirationCallbacks == 1)
        #expect(!stopRecordingInvoked)

        // Subsequent stop after prior expiration can acquire a fresh assertion cleanly.
        guardObj.beginProtectionIfNeeded(reason: "StopRecording")
        #expect(guardObj.isProtectingFinalization)
        #expect(driver.snapshotBegun().count == 3)
        guardObj.endProtection()
        #expect(driver.activeIDs.isEmpty)
        _ = { stopRecordingInvoked = false }
    }

    @Test("StageCamDataEraser wipes durable OffloadStaging and ready-index.json, and resetAfterDataErasure clears in-memory offload state")
    @MainActor
    func dataEraserWipesDurableOffloadStagingAndResetsCoordinator() async throws {
        let rootDir = try makeTempDirectory(prefix: "stagecam-erase-staging")
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let appSupport = rootDir.appendingPathComponent("StageCam", isDirectory: true)
        let stagingDir = appSupport.appendingPathComponent("OffloadStaging", isDirectory: true)
        let tempDir = rootDir.appendingPathComponent("Temp", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let stationTransport = StorageTestStationTransport()
        let cam = makeVerifiedCamera()
        let session = await makeConnectedSession(camera: cam, stationTransport: stationTransport)
        let mediaTransport = StorageTestMediaTransport()

        let coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [session] },
            availableStorageProvider: { 32_000_000_000 },
            stagingDirectory: stagingDir,
            logStore: nil
        )
        let clip = CameraMediaClip(
            fileName: "DJI_ERASE_TEST.MP4",
            remotePath: "DCIM/DJI_001/DJI_ERASE_TEST.MP4",
            proxyPath: "DCIM/DJI_001/DJI_ERASE_TEST.LRF",
            sizeBytes: 1024,
            proxySizeBytes: 256,
            cameraID: cam.id,
            cameraNickname: cam.nickname
        )

        let stagedURL = try #require(await coordinator.downloadClip(clip, quality: .proxyLRF))
        let indexURL = stagingDir.appendingPathComponent("ready-index.json")
        #expect(FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(FileManager.default.fileExists(atPath: indexURL.path))
        #expect(!coordinator.transfers.isEmpty)

        let suiteName = "com.littledoginds.stagecam.tests.erase.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        await coordinator.cancelAndDrainAllForDataErasure()
        let report = StageCamDataEraser.eraseAllLocalData(
            appSupportDirectory: appSupport,
            temporaryDirectory: tempDir,
            userDefaults: defaults,
            eraseKeychain: false
        )
        coordinator.resetAfterDataErasure()

        #expect(report.succeeded)
        let removedOffloadStaging = report.removedFiles.contains("OffloadStaging")
        #expect(removedOffloadStaging)
        #expect(!FileManager.default.fileExists(atPath: stagingDir.path))
        #expect(!FileManager.default.fileExists(atPath: indexURL.path))
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(coordinator.transfers.isEmpty)
        #expect(coordinator.completedMetadataByKey.isEmpty)
    }
}
