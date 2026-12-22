import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(AVFoundation)
import AVFoundation
#endif
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class OffloadTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0x5000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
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
private final class OffloadTestStationTransport: DJIStationTransport {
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
        let handle = OffloadTestHandle(host: host)
        onFrameByHost[host] = onFrame
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02 && frame.cmdId == 0x02 else { return }
            let starting = frame.payload == [0x01]
            Task { @MainActor in
                onFrame(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                ))
                onFrame(makeOffloadStatusFrame(recording: starting))
            }
        }
        return handle
    }

    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}

    func commissionToStation(
        camera: DJIDiscoveredCamera, ssid: String, password: String,
        excludingHosts: Set<String>, progress: @escaping @MainActor (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }

    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

private func makeOffloadStatusFrame(recording: Bool) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 1,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

private final class OffloadInMemoryKitStore: ShowKitPersistence, @unchecked Sendable {
    var kit: ShowKit
    init(_ kit: ShowKit) { self.kit = kit }
    func load() throws -> ShowKit { kit }
    func save(_ kit: ShowKit) throws { self.kit = kit }
}

private final class OffloadInMemorySecretStore: SecretStore, @unchecked Sendable {
    var secrets: [String: String] = [:]
    func readSecret(account: String) throws -> String? { secrets[account] }
    func writeSecret(_ value: String, account: String) throws { secrets[account] = value }
    func deleteSecret(account: String) throws { secrets.removeValue(forKey: account) }
}

private final class MockMediaOffloadTransport: MediaOffloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    var clipsByCamera: [UUID: [CameraMediaClip]] = [:]
    var listCalls = 0
    var listBehavior: (@MainActor (DJIStationSession) async throws -> [CameraMediaClip])?
    var downloadRequests: [(clipID: String, host: String, quality: OffloadQuality, resumeData: Data?)] = []
    var downloadBehavior: (@Sendable (CameraMediaClip, OffloadQuality, Data?, @escaping @Sendable (MediaTransferProgress) -> Void) async throws -> MediaDownloadOutcome)?

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] {
        let behavior = lock.withLock { () -> (@MainActor (DJIStationSession) async throws -> [CameraMediaClip])? in
            listCalls += 1
            return listBehavior
        }
        if let behavior {
            return try await behavior(session)
        }
        return lock.withLock { clipsByCamera[session.cameraID] ?? [] }
    }

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        let behavior = lock.withLock { () -> (@Sendable (CameraMediaClip, OffloadQuality, Data?, @escaping @Sendable (MediaTransferProgress) -> Void) async throws -> MediaDownloadOutcome)? in
            downloadRequests.append((clip.id, host, quality, resumeData))
            return downloadBehavior
        }
        if let behavior {
            return try await behavior(clip, quality, resumeData, onProgress)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-test-\(UUID().uuidString)-\(clip.exportFileName(for: quality))")
        try Data("mock-video-bytes".utf8).write(to: tempURL)
        let bytes = clip.estimatedBytes(for: quality) ?? 16
        onProgress(MediaTransferProgress(bytesWritten: bytes, totalBytesExpected: bytes))
        return MediaDownloadOutcome(localFileURL: tempURL, bytesWritten: bytes, resolvedStorageSlot: clip.storageSlot)
    }
}

private final class RecordingInjectionSpy: @unchecked Sendable {
    private let lock = NSLock()
    var calls: [(source: URL, dest: URL, take: ShowTakeSidecar, camera: TakeCameraRecord?)] = []
    var shouldFail = false

    func inject(
        sourceURL: URL,
        destinationURL: URL,
        take: ShowTakeSidecar,
        camera: TakeCameraRecord?
    ) async throws {
        let fail = lock.withLock { () -> Bool in
            calls.append((sourceURL, destinationURL, take, camera))
            return shouldFail
        }
        if fail {
            throw MediaOffloadError.transferFailed("simulated passthrough error")
        }
        try Data("tagged-mov-bytes".utf8).write(to: destinationURL)
    }
}

// MARK: - Helpers

@MainActor
private func makeTwoCameraHarness(
    availableBytes: UInt64? = 32_000_000_000,
    mediaTransport: MockMediaOffloadTransport = MockMediaOffloadTransport(),
    takes: [ShowTakeSidecar] = [],
    injector: MediaMetadataInjector? = nil
) async -> (
    store: StageControllerStore,
    coordinator: MediaOffloadCoordinator,
    stationTransport: OffloadTestStationTransport,
    camA: KitCamera,
    camB: KitCamera
) {
    let verified: [CameraCapability: CapabilitySupport] = [
        .discover: .confirmed,
        .pair: .confirmed,
        .joinShowNetwork: .confirmed,
        .startStopRecording: .confirmed,
        .recordingState: .confirmed,
    ]
    let camA = KitCamera(
        nickname: "Pocket 4 Pro",
        role: "Wide",
        family: .djiStation,
        modelName: "Osmo Pocket 4 Pro",
        lastKnownHost: "192.168.8.101",
        capabilities: verified
    )
    let camB = KitCamera(
        nickname: "Pocket 3",
        role: "Stage",
        family: .djiStation,
        modelName: "Osmo Pocket 3",
        lastKnownHost: "192.168.8.102",
        capabilities: verified
    )
    let kit = ShowKit(showNetworkSSID: "SHOW", cameras: [camA, camB])
    let stationTransport = OffloadTestStationTransport()
    let sidecarStore = InMemoryShowTakeSidecarStore()
    for take in takes {
        _ = try? sidecarStore.save(take)
    }
    let store = StageControllerStore(
        transport: stationTransport,
        persistence: OffloadInMemoryKitStore(kit),
        secrets: OffloadInMemorySecretStore(),
        takeSidecars: sidecarStore,
        locationProvider: NullLocationTaggingProvider(),
        mediaOffloadTransport: mediaTransport,
        availableStorageProvider: { availableBytes },
        timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
    )
    let coordinator: MediaOffloadCoordinator
    if let injector {
        coordinator = MediaOffloadCoordinator(
            transport: mediaTransport,
            sessionsProvider: { [weak store] in store?.orderedSessions ?? [] },
            takesProvider: { [weak store] in store?.recentTakes ?? [] },
            availableStorageProvider: { availableBytes },
            metadataInjector: injector,
            logStore: nil
        )
    } else {
        coordinator = store.mediaOffload
    }
    return (store, coordinator, stationTransport, camA, camB)
}

private func sampleClip(
    camera: KitCamera,
    fileName: String = "DJI_20260814125250_0034_D.MP4",
    proxyPath: String? = "DCIM/DJI_001/DJI_20260814125250_0034_D.LRF",
    sizeBytes: UInt64 = 2_000_000_000,
    proxySizeBytes: UInt64? = 80_000_000,
    createdAt: Date? = Date(timeIntervalSince1970: 1_786_711_970),
    storageSlot: Int = 0
) -> CameraMediaClip {
    CameraMediaClip(
        fileName: fileName,
        remotePath: "DCIM/DJI_001/\(fileName)",
        proxyPath: proxyPath,
        sizeBytes: sizeBytes,
        proxySizeBytes: proxySizeBytes,
        createdAt: createdAt,
        durationSeconds: 120,
        storageSlot: storageSlot,
        cameraID: camera.id,
        cameraNickname: camera.nickname
    )
}

// MARK: - Test Suite

@Suite("Issue #11 Wireless Clip & Proxy Offload", .serialized)
struct MediaOffloadTests {

    @Test("Recording guard blocks browsing and downloads when ANY connected camera is recording")
    @MainActor
    func blocksWhenAnyCameraRecording() async {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, camB) = await makeTwoCameraHarness(mediaTransport: mock)
        let clipA = sampleClip(camera: camA)
        mock.clipsByCamera[camA.id] = [clipA]

        await store.connectCamera(camA.id)
        await store.connectCamera(camB.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeOffloadStatusFrame(recording: true))

        #expect(offload.recordingBlockReason() == .recordingInProgress(cameraNames: ["Pocket 3"]))
        #expect(offload.isBlockedByRecording)

        let listed = await offload.browseClips(for: camA.id)
        #expect(listed.isEmpty)
        #expect(mock.listCalls == 0)
        #expect(offload.lastError?.contains("Pocket 3") == true)

        let downloaded = await offload.downloadClip(clipA, quality: .proxyLRF)
        #expect(downloaded == nil)
        #expect(mock.downloadRequests.isEmpty)
        if case .failed(let reason) = offload.transferRecord(for: clipA, quality: .proxyLRF)?.status {
            #expect(reason.contains("recording"))
        } else {
            Issue.record("Expected failed transfer status when blocked by recording")
        }
    }

    @Test("Unknown recording state guard blocks browsing and downloads while offline sibling does not")
    @MainActor
    func blocksOnConnectedUnknownAllowsOfflineSibling() async {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, camB) = await makeTwoCameraHarness(mediaTransport: mock)
        let clipA = sampleClip(camera: camA)
        mock.clipsByCamera[camA.id] = [clipA]

        // Connect both: camA is confirmed stopped, camB has not yet reported 0x02/0x80 (.unknown).
        await store.connectCamera(camA.id)
        await store.connectCamera(camB.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        #expect(offload.recordingBlockReason() == .recordingStateUnknown(cameraNames: ["Pocket 3"]))
        let blockedBrowse = await offload.browseClips(for: camA.id)
        #expect(blockedBrowse.isEmpty)
        #expect(mock.listCalls == 0)

        let blockedDownload = await offload.downloadClip(clipA, quality: .proxyLRF)
        #expect(blockedDownload == nil)
        #expect(mock.downloadRequests.isEmpty)

        // Disconnect camB (offline): camA is connected and confirmed stopped -> allowed!
        store.disconnectCamera(camB.id)
        #expect(offload.recordingBlockReason() == nil)
        let listed = await offload.browseClips(for: camA.id)
        #expect(listed == [clipA])
        #expect(mock.listCalls == 1)

        let localURL = await offload.downloadClip(clipA, quality: .proxyLRF)
        #expect(localURL != nil)
        offload.clearDownloadedCache()
    }

    @Test("Recording start immediately cancels in-flight downloads (both Start All and body button)")
    @MainActor
    func autoCancelsInFlightTransfersWhenRecordingStarts() async {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, camB) = await makeTwoCameraHarness(mediaTransport: mock)
        let clipA = sampleClip(camera: camA)

        await store.connectCamera(camA.id)
        await store.connectCamera(camB.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))
        transport.onFrameByHost["192.168.8.102"]?(makeOffloadStatusFrame(recording: false))

        let resumeToken = Data("partial-resume-token".utf8)
        mock.downloadBehavior = { _, _, _, onProgress in
            onProgress(MediaTransferProgress(bytesWritten: 12_000_000, totalBytesExpected: 80_000_000))
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected completion")
            } catch {
                throw MediaTransferCancelledError(resumeData: resumeToken, bytesWritten: 12_000_000)
            }
        }

        // 1. Trigger via physical camera body button (0x02/0x80 recording=true on camB).
        let downloadTask = Task { @MainActor in
            await offload.downloadClip(clipA, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(40))
        #expect(offload.hasActiveTransfers)

        transport.onFrameByHost["192.168.8.102"]?(makeOffloadStatusFrame(recording: true))
        let result = await downloadTask.value
        #expect(result == nil)
        #expect(!offload.hasActiveTransfers)

        if case .paused(let bytes, let reason) = offload.transferRecord(for: clipA, quality: .proxyLRF)?.status {
            #expect(bytes == 12_000_000)
            #expect(reason.contains("recording started"))
        } else {
            Issue.record("Expected paused transfer with preserved progress after body-button recording start")
        }

        // 2. Stop camB, resume download, then trigger via `startAllEligible()`.
        transport.onFrameByHost["192.168.8.102"]?(makeOffloadStatusFrame(recording: false))
        let secondTask = Task { @MainActor in
            await offload.downloadClip(clipA, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(40))
        #expect(offload.hasActiveTransfers)

        _ = await store.startAllEligible()
        let secondResult = await secondTask.value
        #expect(secondResult == nil)
        #expect(mock.downloadRequests.count == 2)
        #expect(mock.downloadRequests[1].resumeData == resumeToken)
        if case .paused(_, let reason) = offload.transferRecord(for: clipA, quality: .proxyLRF)?.status {
            #expect(reason.contains("recording started"))
        } else {
            Issue.record("Expected paused transfer after Start All")
        }
    }

    @Test("Storage preflight warns on tight space, suggests .LRF proxy, and blocks when insufficient")
    @MainActor
    func storagePreflightWarnsAndBlocksSafely() async {
        // 1. Healthy storage (32 GB free) -> .ok
        let healthy = DeviceStoragePreflight.evaluate(
            availableBytes: 32_000_000_000,
            requiredBytes: 2_000_000_000,
            quality: .original
        )
        #expect(healthy.severity == .ok)
        #expect(!healthy.suggestsProxy)

        // 2. Tight storage (4.5 GB free, 2 GB clip -> 2.5 GB remaining < 4 GB warning floor) -> .warning + suggestsProxy
        let tight = DeviceStoragePreflight.evaluate(
            availableBytes: 4_500_000_000,
            requiredBytes: 2_000_000_000,
            quality: .original
        )
        #expect(tight.severity == .warning)
        #expect(tight.suggestsProxy)
        #expect(tight.message?.contains(".LRF Proxy") == true)

        // 3. Insufficient storage (2.5 GB free, 2 GB clip + 1 GB headroom = 3 GB needed) -> .blocked
        let blocked = DeviceStoragePreflight.evaluate(
            availableBytes: 2_500_000_000,
            requiredBytes: 2_000_000_000,
            quality: .original
        )
        #expect(blocked.severity == .blocked)
        #expect(blocked.suggestsProxy)

        // 4. Coordinator enforces preflight block before starting network transfer.
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(
            availableBytes: 2_500_000_000,
            mediaTransport: mock
        )
        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        let big4KClip = sampleClip(camera: camA, sizeBytes: 2_000_000_000, proxySizeBytes: 80_000_000)
        let fullAttempt = await offload.downloadClip(big4KClip, quality: .original)
        #expect(fullAttempt == nil)
        #expect(mock.downloadRequests.isEmpty)
        #expect(offload.lastError?.contains(".LRF Proxy") == true)

        // Same clip succeeds cleanly when switched to lightweight .LRF proxy!
        let proxyAttempt = await offload.downloadClip(big4KClip, quality: .proxyLRF)
        #expect(proxyAttempt != nil)
        #expect(mock.downloadRequests.count == 1)
        #expect(mock.downloadRequests[0].quality == .proxyLRF)
        offload.clearDownloadedCache()
    }

    @Test("Default .LRF proxy vs Full .MP4 selection, missing proxy rejection, and MediaHTTP.Route URLs")
    @MainActor
    func qualitySelectionAndMediaHTTPRouting() async throws {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(mediaTransport: mock)
        #expect(offload.selectedQuality == .proxyLRF)

        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        let clipWithProxy = sampleClip(camera: camA, storageSlot: 1)
        let clipWithoutProxy = sampleClip(camera: camA, fileName: "DJI_20260814125250_0035_D.JPG", proxyPath: nil)

        // Missing proxy must fail cleanly instead of silently pulling a huge original file.
        let missingProxyResult = await offload.downloadClip(clipWithoutProxy, quality: .proxyLRF)
        #expect(missingProxyResult == nil)
        #expect(mock.downloadRequests.isEmpty)
        #expect(offload.lastError?.contains("no .LRF proxy") == true)

        // URL construction via OpenCine MediaHTTP.Route(host:, addressing: .storageQuery).
        let dualProxyURLs = try DJIMediaOffloadTransport.candidateDownloadURLs(
            for: clipWithProxy,
            host: "192.168.8.101",
            quality: .proxyLRF,
            singleSDStorage: false
        )
        #expect(dualProxyURLs.count == 2)
        #expect(dualProxyURLs[0].storage == 1)
        #expect(dualProxyURLs[0].url.absoluteString == "http://192.168.8.101/v2?storage=1&path=DCIM/DJI_001/DJI_20260814125250_0034_D.LRF")
        #expect(dualProxyURLs[1].storage == 0)

        let pocket3OriginalURLs = try DJIMediaOffloadTransport.candidateDownloadURLs(
            for: clipWithProxy,
            host: "192.168.8.102",
            quality: .original,
            singleSDStorage: true
        )
        #expect(pocket3OriginalURLs.count == 1)
        #expect(pocket3OriginalURLs[0].storage == 0)
        #expect(pocket3OriginalURLs[0].url.absoluteString == "http://192.168.8.102/v2?storage=0&path=DCIM/DJI_001/DJI_20260814125250_0034_D.MP4")

        // Proxy export filename renames .LRF to QuickTime/Photos-compatible _proxy.mp4.
        #expect(clipWithProxy.exportFileName(for: .proxyLRF) == "DJI_20260814125250_0034_D_proxy.mp4")
        #expect(clipWithProxy.exportFileName(for: .original) == "DJI_20260814125250_0034_D.MP4")
    }

    @Test("User pause, resume with resumeData, full cancel cleanup, and error recovery")
    @MainActor
    func pauseResumeCancelAndErrorRecovery() async {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(mediaTransport: mock)
        let clipA = sampleClip(camera: camA)

        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        let savedResume = Data("resume-chunk-42".utf8)
        mock.downloadBehavior = { _, _, _, onProgress in
            onProgress(MediaTransferProgress(bytesWritten: 20_000_000, totalBytesExpected: 80_000_000))
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: savedResume, bytesWritten: 20_000_000)
            }
        }

        // Pause retains resumeData.
        let pauseTask = Task { @MainActor in
            await offload.downloadClip(clipA, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(40))
        offload.pauseTransfer(for: clipA, quality: .proxyLRF)
        #expect(await pauseTask.value == nil)
        if case .paused(let bytes, _) = offload.transferRecord(for: clipA, quality: .proxyLRF)?.status {
            #expect(bytes == 20_000_000)
        } else {
            Issue.record("Expected paused state after user pause")
        }

        // Next download receives resumeData and recovers from a transient HTTP 503 error.
        mock.downloadBehavior = { _, _, _, _ in
            throw MediaOffloadError.httpError(statusCode: 503)
        }
        #expect(await offload.downloadClip(clipA, quality: .proxyLRF) == nil)
        #expect(mock.downloadRequests.last?.resumeData == savedResume)
        if case .failed(let msg) = offload.transferRecord(for: clipA, quality: .proxyLRF)?.status {
            #expect(msg.contains("503"))
        } else {
            Issue.record("Expected failed state after HTTP 503")
        }

        // Retry succeeds cleanly once server recovers.
        mock.downloadBehavior = nil
        let recoveredURL = await offload.downloadClip(clipA, quality: .proxyLRF)
        #expect(recoveredURL != nil)
        if let recoveredURL {
            #expect(FileManager.default.fileExists(atPath: recoveredURL.path))
        }

        // Full cancel removes the downloaded temp file and resets status to .idle.
        offload.cancelTransfer(for: clipA, quality: .proxyLRF)
        #expect(offload.transferRecord(for: clipA, quality: .proxyLRF)?.status == .idle)
        if let recoveredURL {
            #expect(!FileManager.default.fileExists(atPath: recoveredURL.path))
        }
    }

    @Test("Optional lossless metadata tagging matches take sidecar, respects opt-in GPS, and degrades safely")
    @MainActor
    func losslessMetadataTaggingHookAndPrivacy() async throws {
        let takeStart = Date(timeIntervalSince1970: 1_786_711_950)
        let loc = try #require(LocationSample(timestampUTC: takeStart, latitude: 37.3318, longitude: -122.0312))

        let mock = MockMediaOffloadTransport()
        let spy = RecordingInjectionSpy()

        let verified: [CameraCapability: CapabilitySupport] = [
            .discover: .confirmed, .pair: .confirmed, .joinShowNetwork: .confirmed,
            .startStopRecording: .confirmed, .recordingState: .confirmed,
        ]
        let camA = KitCamera(
            nickname: "Pocket 4 Pro",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Pocket 4 Pro",
            lastKnownHost: "192.168.8.101",
            capabilities: verified
        )
        let camRecord = TakeCameraRecord(
            cameraID: camA.id,
            nickname: camA.nickname,
            role: camA.role,
            modelName: camA.modelName,
            firmwareVersion: "01.02.1149",
            startedAtUTC: takeStart,
            confirmedStart: true
        )
        // Location tagging is OFF (default privacy invariant).
        let takeNoGPS = ShowTakeSidecar(
            showTitle: "Winter Recital",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(180),
            locationTaggingEnabled: false,
            startLocation: loc,
            locationTrack: [loc],
            cameras: [camRecord],
            markers: [ShowCueMarker(timestampUTC: takeStart.addingTimeInterval(30), elapsedSeconds: 30, label: "Solo")]
        )

        let kit = ShowKit(showNetworkSSID: "SHOW", cameras: [camA])
        let stationTransport = OffloadTestStationTransport()
        let sidecarStore = InMemoryShowTakeSidecarStore()
        _ = try sidecarStore.save(takeNoGPS)
        let store = StageControllerStore(
            transport: stationTransport,
            persistence: OffloadInMemoryKitStore(kit),
            secrets: OffloadInMemorySecretStore(),
            takeSidecars: sidecarStore,
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )
        let offload = MediaOffloadCoordinator(
            transport: mock,
            sessionsProvider: { [weak store] in store?.orderedSessions ?? [] },
            takesProvider: { [weak store] in store?.recentTakes ?? [] },
            availableStorageProvider: { 32_000_000_000 },
            metadataInjector: { source, dest, take, camera in
                try await spy.inject(sourceURL: source, destinationURL: dest, take: take, camera: camera)
            },
            logStore: nil
        )

        await store.connectCamera(camA.id)
        stationTransport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        let clip = sampleClip(camera: camA, createdAt: takeStart.addingTimeInterval(10))
        let taggedURL = await offload.downloadClip(clip, quality: .proxyLRF)
        #expect(taggedURL != nil)
        #expect(spy.calls.count == 1)
        #expect(spy.calls[0].take.showTitle == "Winter Recital")
        #expect(spy.calls[0].take.locationTaggingEnabled == false)
        #expect(spy.calls[0].take.startLocation == nil)
        #expect(spy.calls[0].camera?.cameraID == camA.id)
        if case .completed(_, let metadataTagged) = offload.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(metadataTagged == true)
        } else {
            Issue.record("Expected completed tagged status")
        }

        // Verify AVFoundation metadata items strictly omit GPS when opt-in is false.
        #if canImport(AVFoundation)
        let items = LosslessVideoMetadataInjector.makeMetadataItems(take: spy.calls[0].take, camera: spy.calls[0].camera)
        let locItems = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierLocation)
        #expect(locItems.isEmpty)
        #endif

        offload.clearDownloadedCache()

        // If passthrough remuxing fails, coordinator keeps the downloaded clip safely instead of failing.
        spy.shouldFail = true
        let fallbackURL = await offload.downloadClip(clip, quality: .proxyLRF)
        #expect(fallbackURL != nil)
        if let fallbackURL {
            #expect(FileManager.default.fileExists(atPath: fallbackURL.path))
        }
        if case .completed(_, let metadataTagged) = offload.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(metadataTagged == false)
        } else {
            Issue.record("Expected graceful fallback to untagged completed clip")
        }
        offload.clearDownloadedCache()
    }

    @Test("Connecting a sibling camera with unknown recording state pauses active downloads immediately")
    @MainActor
    func siblingConnectWithUnknownStatePausesActiveDownload() async {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, camB) = await makeTwoCameraHarness(mediaTransport: mock)
        let clipA = sampleClip(camera: camA)

        // Start with only camA online & confirmed stopped; camB is offline.
        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        mock.downloadBehavior = { _, _, _, onProgress in
            onProgress(MediaTransferProgress(bytesWritten: 5_000_000, totalBytesExpected: 80_000_000))
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: nil, bytesWritten: 5_000_000)
            }
        }

        let task = Task { @MainActor in
            await offload.downloadClip(clipA, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(40))
        #expect(offload.hasActiveTransfers)

        // Connect camB without sending 0x02/0x80 yet -> camB connects in `.unknown` state!
        await store.connectCamera(camB.id)
        #expect(await task.value == nil)
        #expect(!offload.hasActiveTransfers)
        // Because resumeData was nil, saved progress must reset to 0 and explain restart.
        if case .paused(let bytes, let reason) = offload.transferRecord(for: clipA, quality: .proxyLRF)?.status {
            #expect(bytes == 0)
            #expect(reason.contains("restart from beginning"))
        } else {
            Issue.record("Expected paused transfer with zero saved bytes when sibling connects in unknown state")
        }
    }

    @Test("Concurrent downloads reserve aggregate storage so two large clips cannot overcommit iPad disk")
    @MainActor
    func concurrentDownloadsReserveStorage() async {
        let mock = MockMediaOffloadTransport()
        // 10 GB free on iPad; each 4K original is 6 GB (plus 1 GB safety floor).
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(
            availableBytes: 10_000_000_000,
            mediaTransport: mock
        )
        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        let clip1 = sampleClip(camera: camA, fileName: "DJI_20260814125250_0001_D.MP4", sizeBytes: 6_000_000_000)
        let clip2 = sampleClip(camera: camA, fileName: "DJI_20260814125250_0002_D.MP4", sizeBytes: 6_000_000_000)

        mock.downloadBehavior = { _, _, _, _ in
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: nil, bytesWritten: 0)
            }
        }

        let firstTask = Task { @MainActor in
            await offload.downloadClip(clip1, quality: .original)
        }
        try? await hostSleep(for: .milliseconds(40))
        #expect(offload.hasActiveTransfers)

        // Second 6 GB original must be blocked because 6 GB is already reserved by clip1!
        let secondResult = await offload.downloadClip(clip2, quality: .original)
        #expect(secondResult == nil)
        #expect(mock.downloadRequests.count == 1)
        #expect(offload.lastError?.contains(".LRF Proxy") == true)

        offload.cancelTransfer(for: clip1, quality: .original)
        _ = await firstTask.value
    }

    @Test("Confirmed storageKnown prevents cross-mount fallback, and endpoint changes discard stale resumeData")
    @MainActor
    func confirmedStorageIdentityAndResumeEndpointBinding() async throws {
        // 1. Confirmed storageKnown clip must NOT fall back to the alternate mount.
        let confirmedClip = CameraMediaClip(
            fileName: "DJI_20260814125250_0034_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0034_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0034_D.LRF",
            sizeBytes: 1_000_000_000,
            storageSlot: 1,
            storageKnown: true,
            cameraID: UUID(),
            cameraNickname: "Action 6"
        )
        let confirmedURLs = try DJIMediaOffloadTransport.candidateDownloadURLs(
            for: confirmedClip,
            host: "192.168.8.104",
            quality: .proxyLRF,
            singleSDStorage: false
        )
        #expect(confirmedURLs.count == 1)
        #expect(confirmedURLs[0].storage == 1)

        // 2. Resume data bound to old connectionGeneration / host is discarded after reconnect.
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(mediaTransport: mock)
        let clipA = sampleClip(camera: camA)

        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        let oldToken = Data("old-host-resume".utf8)
        mock.downloadBehavior = { _, _, _, onProgress in
            onProgress(MediaTransferProgress(bytesWritten: 10_000_000, totalBytesExpected: 80_000_000))
            do {
                try await hostSleep(for: .seconds(10))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: oldToken, bytesWritten: 10_000_000)
            }
        }
        let t1 = Task { @MainActor in await offload.downloadClip(clipA, quality: .proxyLRF) }
        try? await hostSleep(for: .milliseconds(40))
        offload.pauseTransfer(for: clipA, quality: .proxyLRF)
        _ = await t1.value

        // Disconnect and reconnect (advances connectionGeneration & may change host IP).
        store.disconnectCamera(camA.id)
        await store.sessions[camA.id]?.connect(explicitHost: "192.168.8.199", allowBLEFallback: false)
        transport.onFrameByHost["192.168.8.199"]?(makeOffloadStatusFrame(recording: false))

        mock.downloadBehavior = nil
        let url = await offload.downloadClip(clipA, quality: .proxyLRF)
        #expect(url != nil)
        #expect(mock.downloadRequests.count == 2)
        #expect(mock.downloadRequests[1].host == "192.168.8.199")
        #expect(mock.downloadRequests[1].resumeData == nil)
        offload.clearDownloadedCache()
    }

    @Test("Start recording drains active media browse cleanup before locking command channel")
    @MainActor
    func startRecordingDrainsBrowseCleanupBeforeSendingRecord() async {
        let mock = MockMediaOffloadTransport()
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(mediaTransport: mock)

        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        final class FlagBox: @unchecked Sendable {
            var cleanupFinishedBeforeCommandLocked = false
            var browseEntered = false
        }
        let flags = FlagBox()

        mock.listBehavior = { session in
            flags.browseEntered = true
            do {
                try await hostSleep(for: .seconds(10))
                return []
            } catch {
                // Simulate exitPlayback delay; session must NOT have locked isCommandInFlight yet!
                try? await hostSleep(for: .milliseconds(30))
                flags.cleanupFinishedBeforeCommandLocked = !session.isCommandInFlight
                throw CancellationError()
            }
        }

        let browseTask = Task { @MainActor in
            await offload.browseClips(for: camA.id)
        }
        try? await hostSleep(for: .milliseconds(30))
        #expect(flags.browseEntered)

        let outcome = await store.sessions[camA.id]?.startRecording()
        _ = await browseTask.value
        #expect(flags.cleanupFinishedBeforeCommandLocked == true)
        #expect(outcome == .confirmed)
    }

    @Test("TakeSidecarMatcher requires a camera match and never tags unrelated clips by timestamp alone")
    func sidecarMatcherRejectsUnrelatedCameraClip() {
        let takeStart = Date(timeIntervalSince1970: 1_786_711_950)
        let camAID = UUID()
        let camBID = UUID()
        let takeA = ShowTakeSidecar(
            showTitle: "Camera A Only Take",
            startedAtUTC: takeStart,
            stoppedAtUTC: takeStart.addingTimeInterval(120),
            locationTaggingEnabled: false,
            cameras: [
                TakeCameraRecord(
                    cameraID: camAID,
                    nickname: "Pocket 4 Pro",
                    role: "Wide",
                    modelName: "Osmo Pocket 4 Pro",
                    startedAtUTC: takeStart,
                    confirmedStart: true
                ),
            ]
        )
        let unrelatedClipB = CameraMediaClip(
            fileName: "DJI_20260814125250_0099_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0099_D.MP4",
            sizeBytes: 500_000_000,
            createdAt: takeStart.addingTimeInterval(5),
            durationSeconds: 30,
            cameraID: camBID,
            cameraNickname: "Pocket 4 Pro" // Same nickname as camera A, different UUID!
        )
        #expect(TakeSidecarMatcher.match(clip: unrelatedClipB, in: [takeA]) == nil)
    }

    @Test("Truncated/empty downloads are rejected, live headroom aborts oversized transfers, and content IDs distinguish reused paths")
    @MainActor
    func sizeValidationLiveHeadroomAndContentIdentity() async {
        let mock = MockMediaOffloadTransport()
        // 3 GB free on iPad (1 GB safety floor -> max 2 GB usable).
        let (store, offload, transport, camA, _) = await makeTwoCameraHarness(
            availableBytes: 3_000_000_000,
            mediaTransport: mock
        )
        await store.connectCamera(camA.id)
        transport.onFrameByHost["192.168.8.101"]?(makeOffloadStatusFrame(recording: false))

        // 1. Empty / truncated original download must fail and clean up temp file.
        let originalClip = sampleClip(camera: camA, sizeBytes: 500_000_000)
        mock.downloadBehavior = { clip, quality, _, _ in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("truncated-\(UUID().uuidString).mp4")
            try Data("short".utf8).write(to: url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 5, resolvedStorageSlot: clip.storageSlot)
        }
        let truncatedResult = await offload.downloadClip(originalClip, quality: .original)
        #expect(truncatedResult == nil)
        if case .failed(let msg) = offload.transferRecord(for: originalClip, quality: .original)?.status {
            #expect(msg.contains("incomplete"))
        } else {
            Issue.record("Expected failed status on truncated original download")
        }

        // 2. Proxy with unknown size whose actual HTTP Content-Length exceeds remaining headroom aborts live!
        let unknownSizeProxy = CameraMediaClip(
            fileName: "DJI_20260814125250_0077_D.MP4",
            remotePath: "DCIM/DJI_001/DJI_20260814125250_0077_D.MP4",
            proxyPath: "DCIM/DJI_001/DJI_20260814125250_0077_D.LRF",
            sizeBytes: 0,
            proxySizeBytes: nil,
            cameraID: camA.id,
            cameraNickname: camA.nickname
        )
        mock.downloadBehavior = { _, _, _, onProgress in
            // Report actual Content-Length of 2.5 GB (> 3 GB - 1 GB headroom).
            onProgress(MediaTransferProgress(bytesWritten: 1_000_000, totalBytesExpected: 2_500_000_000))
            do {
                try await hostSleep(for: .seconds(5))
                throw MediaOffloadError.transferFailed("unexpected completion")
            } catch {
                throw MediaTransferCancelledError(resumeData: nil, bytesWritten: 1_000_000)
            }
        }
        let oversizedResult = await offload.downloadClip(unknownSizeProxy, quality: .proxyLRF)
        #expect(oversizedResult == nil)
        if case .failed(let msg) = offload.transferRecord(for: unknownSizeProxy, quality: .proxyLRF)?.status {
            #expect(msg.contains("Not enough iPad storage"))
        } else {
            Issue.record("Expected live storage headroom abort on oversized proxy")
        }

        // 3. Reused path on replacement card with different size/timestamp produces distinct clip ID.
        let card1Clip = CameraMediaClip(
            fileName: "DJI_0001.MP4",
            remotePath: "DCIM/DJI_001/DJI_0001.MP4",
            sizeBytes: 100_000_000,
            createdAt: Date(timeIntervalSince1970: 1_786_700_000),
            storageSlot: 0,
            cameraID: camA.id,
            cameraNickname: camA.nickname
        )
        let card2Clip = CameraMediaClip(
            fileName: "DJI_0001.MP4",
            remotePath: "DCIM/DJI_001/DJI_0001.MP4",
            sizeBytes: 250_000_000,
            createdAt: Date(timeIntervalSince1970: 1_786_800_000),
            storageSlot: 0,
            cameraID: camA.id,
            cameraNickname: camA.nickname
        )
        #expect(card1Clip.id != card2Clip.id)
    }

    @Test("Recording start refuses if camera remains in playback mode after drain")
    @MainActor
    func startRecordingRefusesWhenCameraStillInPlaybackMode() async {
        let mock = MockMediaOffloadTransport()
        let (store, _, transport, camA, _) = await makeTwoCameraHarness(mediaTransport: mock)

        await store.connectCamera(camA.id)
        // Craft a 0x02/0x80 frame with playback mode flag (0x4000_0000 at bytes 0..3) and recording=false.
        var payload = [UInt8](repeating: 0, count: 58)
        payload[0] = 0x01 // stopped
        payload[3] = 0x40 // bit 30 of u32(p, 0) -> 0x4000_0000 LE -> inPlayback = true
        payload[57] = 0x01
        transport.onFrameByHost["192.168.8.101"]?(Duml.Frame(
            sender: Duml.rxCamera, receiver: Duml.senderApp, seq: 9,
            flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
        ))

        let session = store.sessions[camA.id]
        #expect(session?.isInPlaybackMode == true)
        let outcome = await session?.startRecording()
        if case .notSent(let reason) = outcome {
            #expect(reason.contains("playback"))
        } else {
            Issue.record("Expected .notSent when camera is still in playback mode, got \(String(describing: outcome))")
        }
    }
}
