import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
@testable import StageCamKit

// MARK: - Test Doubles

@MainActor
private final class HardeningTestHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [Duml.Frame] = []
    var startLiveViewCalls = 0
    var recoverLiveViewCalls = 0
    var mediaBrowsingStates: [Bool] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0x6000

    init(host: String) { self.host = host }

    @discardableResult
    func send(_ frame: Duml.Frame) -> UInt16? {
        guard !isClosed else { return nil }
        let seq = nextSeq
        nextSeq &+= 1
        sentFrames.append(frame)
        onSend?(seq, frame)
        return seq
    }

    func send(_ frame: Duml.Frame, admission: DJICommandAdmission) -> UInt16? {
        guard admission.admits(commandOwner) else { return nil }
        return send(frame)
    }

    func startLiveView(model: CameraModel) {
        startLiveViewCalls += 1
    }

    func recoverStalledLiveView(model: CameraModel) {
        recoverLiveViewCalls += 1
    }

    func setMediaBrowsing(_ browsing: Bool) {
        mediaBrowsingStates.append(browsing)
    }

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class HardeningStationTransport: DJIStationTransport {
    var handlesByHost: [String: HardeningTestHandle] = [:]
    var onFrameByHost: [String: @MainActor (Duml.Frame) -> Void] = [:]
    var autoAckPlayback = true
    var autoAckRecord = true

    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { true }

    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        let handle = HardeningTestHandle(host: host)
        handlesByHost[host] = handle
        onFrameByHost[host] = onFrame
        handle.onSend = { [weak self] seq, frame in
            guard let self else { return }
            if self.autoAckRecord, frame.cmdSet == 0x02, frame.cmdId == 0x02 {
                let starting = frame.payload == [0x01]
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x02, payload: [0x00]
                    ))
                    onFrame(makeHardeningStatusFrame(recording: starting, inPlayback: false))
                }
            } else if self.autoAckPlayback, frame.cmdSet == 0x02, frame.cmdId == 0x0C {
                Task { @MainActor in
                    onFrame(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x0C, payload: [0x00]
                    ))
                }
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

private func makeHardeningStatusFrame(
    recording: Bool,
    inPlayback: Bool = false,
    seq: UInt16 = 1
) -> Duml.Frame {
    var payload = [UInt8](repeating: 0, count: 58)
    payload[0] = recording ? 0x81 : 0x01
    if inPlayback {
        payload[3] = 0x40 // bit 30 of u32(p, 0) -> 0x4000_0000 LE
    }
    payload[57] = 0x01
    return Duml.Frame(
        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
        flags: 0x00, cmdSet: 0x02, cmdId: 0x80, payload: payload
    )
}

private final class HardeningKitStore: ShowKitPersistence, @unchecked Sendable {
    var kit: ShowKit
    init(_ kit: ShowKit) { self.kit = kit }
    func load() throws -> ShowKit { kit }
    func save(_ kit: ShowKit) throws { self.kit = kit }
}

private final class HardeningSecretStore: SecretStore, @unchecked Sendable {
    func readSecret(account: String) throws -> String? { nil }
    func writeSecret(_ value: String, account: String) throws {}
    func deleteSecret(account: String) throws {}
}

private final class ScriptedMediaTransport: MediaOffloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    var listBehavior: (@MainActor (DJIStationSession) async throws -> [CameraMediaClip])?
    var downloadBehavior: (@Sendable (CameraMediaClip, String, OffloadQuality, Data?, @escaping @Sendable (MediaTransferProgress) -> Void) async throws -> MediaDownloadOutcome)?
    var observedDownloadSlots: [Int] = []
    var observedResumeData: [Data?] = []

    @MainActor
    func listClips(for session: DJIStationSession) async throws -> [CameraMediaClip] {
        let behavior = lock.withLock { listBehavior }
        if let behavior {
            return try await behavior(session)
        }
        return []
    }

    func downloadClip(
        _ clip: CameraMediaClip,
        host: String,
        quality: OffloadQuality,
        singleSDStorage: Bool,
        resumeData: Data?,
        onProgress: @escaping @Sendable (MediaTransferProgress) -> Void
    ) async throws -> MediaDownloadOutcome {
        let behavior = lock.withLock { () -> (@Sendable (CameraMediaClip, String, OffloadQuality, Data?, @escaping @Sendable (MediaTransferProgress) -> Void) async throws -> MediaDownloadOutcome)? in
            observedDownloadSlots.append(clip.storageSlot)
            observedResumeData.append(resumeData)
            return downloadBehavior
        }
        if let behavior {
            return try await behavior(clip, host, quality, resumeData, onProgress)
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hardening-\(UUID().uuidString)-\(clip.exportFileName(for: quality))")
        try Data("ok".utf8).write(to: tempURL)
        return MediaDownloadOutcome(
            localFileURL: tempURL,
            bytesWritten: clip.exactManifestBytes(for: quality) ?? 2,
            resolvedStorageSlot: clip.storageSlot
        )
    }
}

@MainActor
private func makeHardeningHarness(
    modelName: String = "Osmo Pocket 3",
    mediaTransport: ScriptedMediaTransport = ScriptedMediaTransport(),
    keepaliveInterval: Duration = .zero
) -> (
    store: StageControllerStore,
    offload: MediaOffloadCoordinator,
    stationTransport: HardeningStationTransport,
    cam: KitCamera
) {
    let verified: [CameraCapability: CapabilitySupport] = [
        .discover: .confirmed,
        .pair: .confirmed,
        .joinShowNetwork: .confirmed,
        .startStopRecording: .confirmed,
        .recordingState: .confirmed,
    ]
    let cam = KitCamera(
        nickname: "Stage Cam",
        role: "Main",
        family: .djiStation,
        modelName: modelName,
        lastKnownHost: "192.168.8.120",
        capabilities: verified
    )
    let kit = ShowKit(showNetworkSSID: "SHOW", cameras: [cam])
    let stationTransport = HardeningStationTransport()
    let store = StageControllerStore(
        transport: stationTransport,
        persistence: HardeningKitStore(kit),
        secrets: HardeningSecretStore(),
        takeSidecars: InMemoryShowTakeSidecarStore(),
        locationProvider: NullLocationTaggingProvider(),
        mediaOffloadTransport: mediaTransport,
        availableStorageProvider: { 32_000_000_000 },
        timing: .init(retransmitDelay: .zero, keepaliveInterval: keepaliveInterval)
    )
    return (store, store.mediaOffload, stationTransport, cam)
}

private func hardeningClip(
    camera: KitCamera,
    fileName: String = "DJI_20260814125250_0034_D.MP4",
    sizeBytes: UInt64 = 1024,
    proxySizeBytes: UInt64? = 256,
    storageSlot: Int = 0,
    storageKnown: Bool = false
) -> CameraMediaClip {
    CameraMediaClip(
        fileName: fileName,
        remotePath: "DCIM/DJI_001/\(fileName)",
        proxyPath: "DCIM/DJI_001/\((fileName as NSString).deletingPathExtension).LRF",
        sizeBytes: sizeBytes,
        proxySizeBytes: proxySizeBytes,
        createdAt: Date(timeIntervalSince1970: 1_786_711_970),
        durationSeconds: 10,
        storageSlot: storageSlot,
        storageKnown: storageKnown,
        cameraID: camera.id,
        cameraNickname: camera.nickname
    )
}

// MARK: - Hardening Regression Suite (Issue #104)

@Suite("Issue #104 Media Offload Playback Ownership & Integrity Hardening", .serialized)
struct MediaOffloadHardeningTests {

    // MARK: P1-06 — Exclusive playback ownership lock

    @Test("P1-06: Media browse ownership blocks 02/8E Inspector GETs, settings, tracking polls, and preview recovery until released or generation advances")
    @MainActor
    func playbackOwnershipBlocksInspectorTrackingAndPreviewRecovery() async throws {
        let (store, _, transport, cam) = makeHardeningHarness(
            modelName: "Osmo Pocket 3",
            keepaliveInterval: .milliseconds(30)
        )
        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        let handle = try #require(transport.handlesByHost["192.168.8.120"])
        transport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false))

        let ownerA = UUID()
        let genA = session.connectionGeneration
        session.setMediaBrowseActive(true, ownerID: ownerA, expectedGeneration: genA)
        session.setMediaWireHeld(true, ownerID: ownerA, expectedGeneration: genA)
        #expect(session.isMediaBrowseHoldingCamera)
        #expect(session.controls.isBusy)
        #expect(!session.controls.isAllowed(safety: .liveSafe))
        #expect(!session.controls.isAllowed(safety: .preRollOnly))

        // Arm tracking + live preview while browse holds camera.
        session.setConfirmedTracking(
            active: true,
            box: TrackingBox(x: 0.4, y: 0.4, width: 0.2, height: 0.2)
        )
        session.setLivePreviewActive(true)
        let baselineFrames = handle.sentFrames.count
        let baselineStartLV = handle.startLiveViewCalls
        let baselineRecoverLV = handle.recoverLiveViewCalls

        // Inspector 02/8E GET refreshState and setting writes must emit zero frames.
        await session.controls.refreshState()
        let writeOutcome = await session.controls.setExposureMode(.manual)
        if case .blockedBusy = writeOutcome {
            // Expected
        } else {
            Issue.record("Expected .blockedBusy during media browse, got \(writeOutcome)")
        }

        // Let several keepalive ticks run: zero tracking polls (02/A5) and zero preview recovery calls!
        try? await hostSleep(for: .milliseconds(100))
        let newFrames = Array(handle.sentFrames.dropFirst(baselineFrames))
        var sawInspectorOrTrackingFrame = false
        for frame in newFrames {
            if frame.cmdSet == 0x02 && (frame.cmdId == 0x8E || frame.cmdId == 0xA5 || frame.cmdId == 0x1E || frame.cmdId == 0x18) {
                sawInspectorOrTrackingFrame = true
            }
        }
        #expect(!sawInspectorOrTrackingFrame)
        #expect(handle.startLiveViewCalls == baselineStartLV)
        #expect(handle.recoverLiveViewCalls == baselineRecoverLV)

        // Wrong owner cannot prematurely release ownership.
        session.setMediaBrowseActive(false, ownerID: UUID(), expectedGeneration: genA)
        session.setMediaWireHeld(false, ownerID: UUID(), expectedGeneration: genA)
        #expect(session.isMediaBrowseHoldingCamera)

        // Correct owner releases cleanly.
        session.setMediaWireHeld(false, ownerID: ownerA, expectedGeneration: genA)
        session.setMediaBrowseActive(false, ownerID: ownerA, expectedGeneration: genA)
        #expect(!session.isMediaBrowseHoldingCamera)
        #expect(session.controls.isAllowed(safety: .liveSafe))

        // Ownership also auto-clears on disconnect / link generation change.
        let ownerB = UUID()
        session.setMediaBrowseActive(true, ownerID: ownerB, expectedGeneration: session.connectionGeneration)
        #expect(session.isMediaBrowseHoldingCamera)
        store.disconnectCamera(cam.id)
        #expect(!session.isMediaBrowseHoldingCamera)
    }

    // MARK: P1-07 — Atomic browse operation ownership & handler isolation

    @Test("P1-07: Overlapping browse operations serialize cleanly, isolate handlers, and never publish stale catalogs")
    @MainActor
    func overlappingBrowseOperationsIsolateHandlerAndCatalog() async throws {
        let transport = ScriptedMediaTransport()
        let (store, offload, stationTransport, cam) = makeHardeningHarness(mediaTransport: transport)
        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false))

        let staleClip = hardeningClip(camera: cam, fileName: "STALE_0001.MP4")
        let freshClip = hardeningClip(camera: cam, fileName: "FRESH_0002.MP4")

        final class Counter: @unchecked Sendable {
            var invocation = 0
            var activeConcurrent = 0
            var maxConcurrent = 0
        }
        let counter = Counter()

        transport.listBehavior = { _ in
            counter.invocation += 1
            let call = counter.invocation
            counter.activeConcurrent += 1
            counter.maxConcurrent = max(counter.maxConcurrent, counter.activeConcurrent)
            defer { counter.activeConcurrent -= 1 }

            if call == 1 {
                // First browse ignores cancellation and returns a stale catalog after a delay.
                try? await hostSleep(for: .milliseconds(80))
                return [staleClip]
            } else {
                try? await hostSleep(for: .milliseconds(20))
                return [freshClip]
            }
        }

        let browse1 = Task { @MainActor in await offload.browseClips(for: cam.id) }
        try? await hostSleep(for: .milliseconds(15))
        let browse2 = Task { @MainActor in await offload.browseClips(for: cam.id) }
        let browse3 = Task { @MainActor in await offload.browseClips(for: cam.id) }

        _ = await browse1.value
        _ = await browse2.value
        let result3 = await browse3.value

        #expect(counter.maxConcurrent == 1)
        #expect(result3 == [freshClip])
        #expect(offload.clipsByCameraID[cam.id] == [freshClip])
        #expect(offload.browsingCameraID == nil)

        // Token-guarded chunk handler cleanup: retiring owner 1 cannot clear owner 2's handler.
        let owner1 = UUID()
        let owner2 = UUID()
        var owner2Frames = 0
        session.installMediaChunkFrameHandler(ownerID: owner1) { _ in }
        session.installMediaChunkFrameHandler(ownerID: owner2) { _ in
            owner2Frames += 1
        }
        session.clearMediaChunkFrameHandler(ownerID: owner1)
        let dummyChunk = Duml.Frame(
            sender: 0, receiver: 0, seq: 1, flags: 0,
            cmdSet: 0x00, cmdId: 0x27,
            payload: [0x4A, 0x04, 0, 0, 1, 0, 0, 0, 0, 0]
        )
        stationTransport.onFrameByHost["192.168.8.120"]?(dummyChunk)
        #expect(owner2Frames == 1)
        session.clearMediaChunkFrameHandler(ownerID: owner2)
        stationTransport.onFrameByHost["192.168.8.120"]?(dummyChunk)
        #expect(owner2Frames == 1)
    }

    // MARK: P1-08 — Strong port retention

    @Test("P1-08: ActiveMediaBrowseRetention keeps weakly-referenced port alive across async suspension through retirement")
    @MainActor
    func strongPortRetentionSurvivesAsyncBrowseAndRetire() async {
        @MainActor final class WeakPortBox {
            var retiredChecks = 0
        }
        @MainActor final class WeakPortService {
            weak var port: WeakPortBox?
            init(port: WeakPortBox) { self.port = port }
            func retire() {
                if let port {
                    port.retiredChecks += 1
                }
            }
        }

        weak var observedPort: WeakPortBox?
        var portAliveDuringBrowse = false
        var portAliveAtRetire = false

        do {
            var localPort: WeakPortBox? = WeakPortBox()
            observedPort = localPort
            let service = WeakPortService(port: localPort!)
            let retention = ActiveMediaBrowseRetention(port: localPort!, service: service)
            // Drop the local strong variable (simulating Release ARC shortening of local `port`).
            localPort = nil

            try? await hostSleep(for: .milliseconds(15))
            portAliveDuringBrowse = (service.port != nil)

            retention.retire { svc, _ in
                portAliveAtRetire = (svc.port != nil)
                svc.retire()
            }
            #expect(retention.port.retiredChecks == 1)
        }

        #expect(portAliveDuringBrowse)
        #expect(portAliveAtRetire)
        #expect(observedPort == nil)
    }

    // MARK: P1-09 — Fresh post-exit 0x02/0x80 playback verification

    @Test("P1-09: Entering playback requires fresh post-exit 0x02/0x80 with inPlayback==false even when preview is hidden and cached inPlayback is stale false")
    @MainActor
    func freshPostExit0280RequiredBeforeUnblockingRecording() async throws {
        let (store, _, transport, cam) = makeHardeningHarness()
        _ = store.updatePreferences { $0.autoShowInlinePreviewOnConnect = false }
        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        // Establish initial confirmed-stopped telemetry with inPlayback == false (obs #1).
        transport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false))
        #expect(session.status0280ObservationCount == 1)
        #expect(!session.isInPlaybackMode)
        #expect(!session.isPlaybackExitUncertain)

        // Preview is hidden (`isLivePreviewRequested == false`).
        #expect(!session.isLivePreviewRequested)

        // Enter playback while browse holds the camera: immediately marks playback exit uncertain
        // and blocks Start Recording, even though no `inPlayback == true` 0x02/0x80 frame has arrived yet!
        let browseOwner = UUID()
        session.setMediaBrowseActive(true, ownerID: browseOwner, expectedGeneration: session.connectionGeneration)
        session.noteMediaPlaybackEntered()
        #expect(session.isPlaybackExitUncertain)

        // A pre-exit 0x02/0x80 arriving BEFORE exitPlayback is requested must NOT clear uncertainty.
        transport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false, seq: 2))
        #expect(session.status0280ObservationCount == 2)
        #expect(session.isPlaybackExitUncertain)

        let blockedStart = await session.startRecording()
        if case .notSent(let reason) = blockedStart {
            #expect(reason.contains("playback"))
        } else {
            Issue.record("Expected Start Recording blocked while playback exit is uncertain, got \(blockedStart)")
        }

        // Verify MediaPlaybackReturnTracker refuses stale cached `inPlayback == false` with hidden preview.
        let tracker = MediaPlaybackReturnTracker(session: session, expectedEpoch: session.connectionGeneration)
        #expect(tracker.pictureFresh() == true)
        #expect(tracker.inPlayback() == true)
        #expect(
            MediaLiveResume.action(
                attempt: 1,
                inPlayback: tracker.inPlayback(),
                exitAcknowledged: false,
                pictureFresh: tracker.pictureFresh()
            ) == .exitPlayback
        )

        // Send exitPlayback (`0x02/0x0C`): camera ACKs 0x00, but NO post-exit 0x02/0x80 has arrived yet.
        let exitAcked = await tracker.exitPlayback()
        #expect(exitAcked)
        #expect(session.isPlaybackExitUncertain)
        #expect(tracker.inPlayback() == true)
        #expect(
            MediaLiveResume.action(
                attempt: 2,
                inPlayback: tracker.inPlayback(),
                exitAcknowledged: true,
                pictureFresh: tracker.pictureFresh()
            ) == .exitPlayback
        )

        // Even if `completed(restored: true)` is called prematurely without a fresh 0x02/0x80, uncertainty stays true!
        tracker.completed(restored: true)
        #expect(session.isPlaybackExitUncertain)

        // A fresh post-exit 0x02/0x80 still reporting inPlayback == true keeps uncertainty armed.
        transport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: true, seq: 3))
        #expect(session.isInPlaybackMode)
        #expect(session.isPlaybackExitUncertain)
        #expect(tracker.inPlayback() == true)

        // Finally, a strictly newer post-exit 0x02/0x80 confirms inPlayback == false -> clears uncertainty!
        transport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false, seq: 4))
        #expect(!session.isInPlaybackMode)
        #expect(!session.isPlaybackExitUncertain)
        #expect(tracker.inPlayback() == false)
        #expect(
            MediaLiveResume.action(
                attempt: 3,
                inPlayback: tracker.inPlayback(),
                exitAcknowledged: true,
                pictureFresh: tracker.pictureFresh()
            ) == .done
        )
        tracker.completed(restored: true)
        session.setMediaBrowseActive(false, ownerID: browseOwner, expectedGeneration: session.connectionGeneration)
        #expect(!session.isPlaybackExitUncertain)

        // Start Recording is now permitted and confirms cleanly.
        let confirmedStart = await session.startRecording()
        #expect(confirmedStart == .confirmed)
    }

    // MARK: N30–N34, N37–N38 — Manifest framing & HTTP transfer integrity

    @Test("N30: MediaManifestFrameFilter drops premature 4A 03 state frames, preserves DUML sequence order, and deduplicates retransmits")
    func manifestFrameFilterGuardsEarly4A03AndPreservesChunkOrder() {
        var filter = MediaManifestFrameFilter()
        let startFrame = Duml.Frame(
            sender: 0, receiver: 0, seq: 10, flags: 0,
            cmdSet: 0x00, cmdId: 0x27,
            payload: [0x4A, 0x04, 0, 0, 1, 0, 0, 0, 0, 0]
        )
        let earlyEndFrame = Duml.Frame(
            sender: 0, receiver: 0, seq: 11, flags: 0,
            cmdSet: 0x00, cmdId: 0x27,
            payload: [0x4A, 0x03, 0, 0, 1, 0, 0, 0, 0, 0]
        )
        let chunk2 = Duml.Frame(
            sender: 0, receiver: 0, seq: 13, flags: 0,
            cmdSet: 0x00, cmdId: 0x27,
            payload: [0x4A, 0x01, 0, 0, 1, 0, 0, 0, 0, 0, 0xCC, 0xDD]
        )
        let chunk1 = Duml.Frame(
            sender: 0, receiver: 0, seq: 12, flags: 0,
            cmdSet: 0x00, cmdId: 0x27,
            payload: [0x4A, 0x01, 0, 0, 1, 0, 0, 0, 0, 0, 0xAA, 0xBB]
        )
        let realEndFrame = Duml.Frame(
            sender: 0, receiver: 0, seq: 14, flags: 0,
            cmdSet: 0x00, cmdId: 0x27,
            payload: [0x4A, 0x03, 0, 0, 1, 0, 0, 0, 0, 0]
        )

        // Streaming filter (used by iOS DjiAppleMediaService) drops premature 4A 03, buffers & dedups
        // out-of-order 4A 01 chunks, and flushes them in wrap-safe DUML sequence order on valid 4A 03.
        var streaming = MediaManifestFrameFilter()
        let dStart = streaming.ingestStreaming(startFrame)
        let dEarlyEnd = streaming.ingestStreaming(earlyEndFrame)
        let dChunk2 = streaming.ingestStreaming(chunk2)
        let dChunk1 = streaming.ingestStreaming(chunk1)
        let dChunk1Dup = streaming.ingestStreaming(chunk1)
        let dRealEnd = streaming.ingestStreaming(realEndFrame)
        if case .forwardImmediate(let f) = dStart {
            #expect(f.seq == 10)
        } else {
            Issue.record("Expected 4A 04 start frame forwarded immediately")
        }
        if case .drop = dEarlyEnd {
            // Expected
        } else {
            Issue.record("Expected premature 4A 03 dropped")
        }
        if case .buffered(let c2) = dChunk2 { #expect(c2 == 1) } else { Issue.record("Expected chunk2 buffered") }
        if case .buffered(let c1) = dChunk1 { #expect(c1 == 1) } else { Issue.record("Expected chunk1 buffered") }
        if case .drop = dChunk1Dup {
            // Expected duplicate retransmit dropped
        } else {
            Issue.record("Expected duplicate chunk1 dropped")
        }
        if case .flush(let cEnd, let flushed) = dRealEnd {
            #expect(cEnd == 1)
            #expect(flushed.map(\.seq) == [12, 13, 14])
        } else {
            Issue.record("Expected ordered flush on valid 4A 03")
        }

        // Ordered assembler drops early 4A 03, reorders out-of-order seq 13 before seq 12, and dedups chunk1 retransmit.
        let bufStart = filter.bufferForOrderedAssembly(startFrame)
        let bufEarlyEnd = filter.bufferForOrderedAssembly(earlyEndFrame)
        let bufChunk2 = filter.bufferForOrderedAssembly(chunk2)
        let bufChunk1 = filter.bufferForOrderedAssembly(chunk1)
        let bufChunk1Dup = filter.bufferForOrderedAssembly(chunk1)
        let bufRealEnd = filter.bufferForOrderedAssembly(realEndFrame)
        #expect(bufStart)
        #expect(!bufEarlyEnd)
        #expect(bufChunk2)
        #expect(bufChunk1)
        #expect(!bufChunk1Dup)
        #expect(bufRealEnd)

        let assembler = filter.makeOrderedAssembler()
        #expect(assembler.assembled(counter: 1) == [0xAA, 0xBB, 0xCC, 0xDD])
        #expect(assembler.didEnd(counter: 1))
    }

    @Test("N31: HTTP validator enforces exact manifest size and valid Content-Range coverage on 200 and 206 transfers")
    func httpValidatorEnforcesExactSizeAndContentRange() {
        // Exact 200 OK passes.
        #expect(
            MediaHTTPTransferValidator.validate(
                statusCode: 200,
                expectedContentLength: 1000,
                contentRangeHeader: nil,
                isResumedTransfer: false,
                fileSizeOnDisk: 1000,
                exactManifestBytes: 1000
            ) == nil
        )

        // Oversized 200 OK against manifest is rejected.
        let oversized = MediaHTTPTransferValidator.validate(
            statusCode: 200,
            expectedContentLength: 1200,
            contentRangeHeader: nil,
            isResumedTransfer: false,
            fileSizeOnDisk: 1200,
            exactManifestBytes: 1000
        )
        #expect(oversized != nil)

        // Truncated 200 OK against Content-Length is rejected.
        let truncated = MediaHTTPTransferValidator.validate(
            statusCode: 200,
            expectedContentLength: 1000,
            contentRangeHeader: nil,
            isResumedTransfer: false,
            fileSizeOnDisk: 900,
            exactManifestBytes: nil
        )
        #expect(truncated != nil)

        // Valid resumed HTTP 206 covering bytes 400-999/1000 with 1000 B assembled on disk passes.
        #expect(
            MediaHTTPTransferValidator.validate(
                statusCode: 206,
                expectedContentLength: 600,
                contentRangeHeader: "bytes 400-999/1000",
                isResumedTransfer: true,
                fileSizeOnDisk: 1000,
                exactManifestBytes: 1000
            ) == nil
        )

        // HTTP 206 missing Content-Range is rejected.
        #expect(
            MediaHTTPTransferValidator.validate(
                statusCode: 206,
                expectedContentLength: 600,
                contentRangeHeader: nil,
                isResumedTransfer: true,
                fileSizeOnDisk: 1000,
                exactManifestBytes: 1000
            ) != nil
        )

        // HTTP 206 whose Content-Range stops before EOF (bytes 400-899/1000) is rejected.
        #expect(
            MediaHTTPTransferValidator.validate(
                statusCode: 206,
                expectedContentLength: 500,
                contentRangeHeader: "bytes 400-899/1000",
                isResumedTransfer: true,
                fileSizeOnDisk: 900,
                exactManifestBytes: 1000
            ) != nil
        )

        // HTTP 206 on a fresh (non-resumed) request starting at offset > 0 is rejected.
        #expect(
            MediaHTTPTransferValidator.validate(
                statusCode: 206,
                expectedContentLength: 600,
                contentRangeHeader: "bytes 400-999/1000",
                isResumedTransfer: false,
                fileSizeOnDisk: 1000,
                exactManifestBytes: 1000
            ) != nil
        )

        // HTTP 206 whose Content-Range total disagrees with manifest size is rejected.
        #expect(
            MediaHTTPTransferValidator.validate(
                statusCode: 206,
                expectedContentLength: 600,
                contentRangeHeader: "bytes 400-999/1000",
                isResumedTransfer: true,
                fileSizeOnDisk: 1000,
                exactManifestBytes: 2048
            ) != nil
        )

        // HTTP 206 with unsatisfied range `bytes */1000` is rejected.
        #expect(MediaHTTPTransferValidator.parseContentRange("bytes */1000") == nil)
    }

    @Test("N32: Coordinator rejects oversized downloads, prevents cancelled or disconnected downloads from publishing completed")
    @MainActor
    func cancelledDisconnectedAndOversizedDownloadsNeverPublishCompleted() async throws {
        let transport = ScriptedMediaTransport()
        let (store, offload, stationTransport, cam) = makeHardeningHarness(mediaTransport: transport)
        await store.connectCamera(cam.id)
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false))

        let clip = hardeningClip(camera: cam, sizeBytes: 1024, proxySizeBytes: 256)

        final class URLBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: URL?
            func set(_ url: URL) { lock.withLock { value = url } }
            func get() -> URL? { lock.withLock { value } }
        }

        // 1. Oversized download (2048 bytes for 1024-byte original) is rejected and temp file deleted.
        let oversizedURL = URLBox()
        transport.downloadBehavior = { clip, _, _, _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("oversized-\(UUID().uuidString).mp4")
            try Data(repeating: 0xAA, count: 2048).write(to: url)
            oversizedURL.set(url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 2048, resolvedStorageSlot: clip.storageSlot)
        }
        let oversizedResult = await offload.downloadClip(clip, quality: .original)
        #expect(oversizedResult == nil)
        if let url = oversizedURL.get() {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        if case .failed(let msg) = offload.transferRecord(for: clip, quality: .original)?.status {
            #expect(msg.contains("mismatch"))
        } else {
            Issue.record("Expected failed status for oversized download")
        }

        // 2. Download whose transport ignores Task cancellation and returns a file MUST NOT publish `.completed`.
        let ignoredCancelURL = URLBox()
        transport.downloadBehavior = { clip, _, _, _, _ in
            try? await hostSleep(for: .milliseconds(60))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString).mp4")
            try Data(repeating: 0xBB, count: 256).write(to: url)
            ignoredCancelURL.set(url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 256, resolvedStorageSlot: clip.storageSlot)
        }
        let cancelledTask = Task { @MainActor in
            await offload.downloadClip(clip, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(15))
        offload.cancelTransfer(for: clip, quality: .proxyLRF)
        let cancelResult = await cancelledTask.value
        #expect(cancelResult == nil)
        #expect(offload.transferRecord(for: clip, quality: .proxyLRF)?.status == .idle)
        if let url = ignoredCancelURL.get() {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }

        // 3. Download whose camera session disconnects mid-transfer MUST NOT publish `.completed`.
        let disconnectedURL = URLBox()
        transport.downloadBehavior = { clip, _, _, _, _ in
            try? await hostSleep(for: .milliseconds(60))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("disc-\(UUID().uuidString).mp4")
            try Data(repeating: 0xCC, count: 256).write(to: url)
            disconnectedURL.set(url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 256, resolvedStorageSlot: clip.storageSlot)
        }
        let disconnectTask = Task { @MainActor in
            await offload.downloadClip(clip, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(15))
        store.disconnectCamera(cam.id)
        let disconnectResult = await disconnectTask.value
        #expect(disconnectResult == nil)
        if let url = disconnectedURL.get() {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        if case .failed = offload.transferRecord(for: clip, quality: .proxyLRF)?.status {
            // Expected
        } else {
            Issue.record("Expected failed status when session disconnected mid-download")
        }
    }

    @Test("N33/N34: Resolved storage slot after fallback is preserved across resumeData, and prior completed URL is cleaned up on re-download")
    @MainActor
    func resolvedStorageSlotPreservedAcrossResumeAndPriorURLCleanedUp() async throws {
        // 1. ResumeData plist URL parser extracts resolved fallback storage slot accurately.
        let plistDict: [String: Any] = [
            "NSURLSessionDownloadURL": "http://192.168.8.120/v2?storage=1&path=DCIM/DJI_001/CLIP.LRF"
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .binary, options: 0)
        #expect(DJIMediaOffloadTransport.storageSlot(fromResumeData: plistData) == 1)

        // 2. Coordinator preserves fallback resolvedStorageSlot=1 across pause -> resume on dual-mount body.
        let transport = ScriptedMediaTransport()
        let (store, offload, stationTransport, cam) = makeHardeningHarness(
            modelName: "Osmo Pocket 4 Pro",
            mediaTransport: transport
        )
        await store.connectCamera(cam.id)
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false))

        let clip = hardeningClip(camera: cam, sizeBytes: 1024, proxySizeBytes: 256, storageSlot: 0, storageKnown: false)

        transport.downloadBehavior = { _, _, _, _, _ in
            do {
                try await hostSleep(for: .seconds(5))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                // Simulate cancellation after cross-mount fallback succeeded on slot 1.
                throw MediaTransferCancelledError(
                    resumeData: plistData,
                    bytesWritten: 128,
                    resolvedStorageSlot: 1
                )
            }
        }
        let t1 = Task { @MainActor in await offload.downloadClip(clip, quality: .proxyLRF) }
        try? await hostSleep(for: .milliseconds(25))
        offload.pauseTransfer(for: clip, quality: .proxyLRF)
        #expect(await t1.value == nil)

        // Resume: coordinator must pass effectiveClip.storageSlot == 1 along with resumeData!
        transport.downloadBehavior = { clip, _, _, _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("first-complete-\(UUID().uuidString).mp4")
            try Data(repeating: 0x11, count: 256).write(to: url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 256, resolvedStorageSlot: clip.storageSlot)
        }
        let firstURL = try #require(await offload.downloadClip(clip, quality: .proxyLRF))
        #expect(transport.observedDownloadSlots == [0, 1])
        #expect(transport.observedResumeData.last == plistData)
        #expect(FileManager.default.fileExists(atPath: firstURL.path))

        // 3. Re-download the same completed clip: prior completed URL is captured before overwriting
        // `.downloading` and deleted once the replacement completes!
        transport.downloadBehavior = { clip, _, _, _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("second-complete-\(UUID().uuidString).mp4")
            try Data(repeating: 0x22, count: 256).write(to: url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 256, resolvedStorageSlot: clip.storageSlot)
        }
        let secondURL = try #require(await offload.downloadClip(clip, quality: .proxyLRF))
        #expect(secondURL != firstURL)
        #expect(!FileManager.default.fileExists(atPath: firstURL.path))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))
        offload.clearDownloadedCache()
    }

    @Test("N37/N38: cancelAndDrainForRecording awaits active download tasks as well as browse tasks")
    @MainActor
    func cancelAndDrainForRecordingDrainsActiveDownloads() async {
        let transport = ScriptedMediaTransport()
        let (store, offload, stationTransport, cam) = makeHardeningHarness(mediaTransport: transport)
        await store.connectCamera(cam.id)
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false))

        let clip = hardeningClip(camera: cam, sizeBytes: 1024, proxySizeBytes: 256)

        final class DrainFlag: @unchecked Sendable {
            var downloadCleanupDone = false
        }
        let flag = DrainFlag()

        transport.downloadBehavior = { _, _, _, _, _ in
            do {
                try await hostSleep(for: .seconds(5))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                try? await hostSleep(for: .milliseconds(40))
                flag.downloadCleanupDone = true
                throw MediaTransferCancelledError(resumeData: nil, bytesWritten: 0)
            }
        }

        let downloadTask = Task { @MainActor in
            await offload.downloadClip(clip, quality: .proxyLRF)
        }
        try? await hostSleep(for: .milliseconds(20))
        #expect(offload.hasActiveTransfers)

        await offload.cancelAndDrainForRecording()
        #expect(flag.downloadCleanupDone)
        #expect(!offload.hasActiveTransfers)
        _ = await downloadTask.value
    }

    // MARK: Codex Adversarial Review Regressions

    @Test("Codex P1/P2: Datalink mediaBrowsing gate syncs, teardown clears chunk closure, and cancel-retry preserves previous completed file")
    @MainActor
    func datalinkGateTeardownAndRetryCancelPreservation() async throws {
        let transport = ScriptedMediaTransport()
        let (store, offload, stationTransport, cam) = makeHardeningHarness(
            modelName: "Osmo Pocket 4 Pro",
            mediaTransport: transport
        )
        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        let handle = try #require(stationTransport.handlesByHost["192.168.8.120"])
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false))

        // 1. Playback ownership propagates to DJIDatalinkHandle.setMediaBrowsing(_:).
        let owner = UUID()
        session.setMediaBrowseActive(true, ownerID: owner, expectedGeneration: session.connectionGeneration)
        #expect(handle.mediaBrowsingStates.last == true)
        session.setMediaBrowseActive(false, ownerID: owner, expectedGeneration: session.connectionGeneration)
        #expect(handle.mediaBrowsingStates.last == false)

        // 2. Cancelling an in-flight replacement download restores the prior completed file instead of deleting it.
        let clip = hardeningClip(camera: cam, sizeBytes: 1024, proxySizeBytes: 256, storageSlot: 0, storageKnown: false)
        transport.downloadBehavior = { clip, _, _, _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("kept-prev-\(UUID().uuidString).mp4")
            try Data(repeating: 0x55, count: 256).write(to: url)
            return MediaDownloadOutcome(localFileURL: url, bytesWritten: 256, resolvedStorageSlot: clip.storageSlot)
        }
        let initialURL = try #require(await offload.downloadClip(clip, quality: .proxyLRF))
        #expect(FileManager.default.fileExists(atPath: initialURL.path))

        transport.downloadBehavior = { _, _, _, _, _ in
            do {
                try await hostSleep(for: .seconds(5))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: nil, bytesWritten: 0)
            }
        }
        let retryTask = Task { @MainActor in await offload.downloadClip(clip, quality: .proxyLRF) }
        try? await hostSleep(for: .milliseconds(25))
        offload.cancelTransfer(for: clip, quality: .proxyLRF)
        #expect(await retryTask.value == nil)
        #expect(FileManager.default.fileExists(atPath: initialURL.path))
        if case .completed(let restoredURL, _) = offload.transferRecord(for: clip, quality: .proxyLRF)?.status {
            #expect(restoredURL == initialURL)
        } else {
            Issue.record("Expected previous completed file restored after cancelling retry")
        }

        // 3. Saved resume slot conflicting with confirmed storageKnown is discarded.
        let resumeSlot1 = Data("storage=1".utf8)
        transport.downloadBehavior = { _, _, _, _, _ in
            do {
                try await hostSleep(for: .seconds(5))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                throw MediaTransferCancelledError(resumeData: resumeSlot1, bytesWritten: 64, resolvedStorageSlot: 1)
            }
        }
        let pauseTask = Task { @MainActor in await offload.downloadClip(clip, quality: .original) }
        try? await hostSleep(for: .milliseconds(25))
        offload.pauseTransfer(for: clip, quality: .original)
        _ = await pauseTask.value

        // Later manifest confirms slot 0 (`storageKnown == true`) for the exact same clip ID.
        var confirmedSlot0Clip = clip
        confirmedSlot0Clip.storageSlot = 0
        confirmedSlot0Clip.storageKnown = true
        transport.downloadBehavior = nil
        let confirmedURL = await offload.downloadClip(confirmedSlot0Clip, quality: .original)
        #expect(confirmedURL != nil)
        #expect(transport.observedDownloadSlots.last == 0)
        #expect(transport.observedResumeData.last == .some(nil))
        offload.clearDownloadedCache()

        // 4. Disconnect clears onMediaChunkFrame closure alongside its token.
        var staleHandlerCalls = 0
        session.installMediaChunkFrameHandler(ownerID: UUID()) { _ in
            staleHandlerCalls += 1
        }
        store.disconnectCamera(cam.id)
        #expect(session.onMediaChunkFrame == nil)
        #expect(staleHandlerCalls == 0)
    }

    @Test("Codex P1/P2: FIFO pre-exit 02/80 fencing, preview-exhausted exit preservation, unknown-telemetry recovery, and drain gate")
    @MainActor
    func fifoExitFencePreviewSeparationUnknownRecoveryAndDrainGate() async throws {
        let transport = ScriptedMediaTransport()
        let (store, offload, stationTransport, cam) = makeHardeningHarness(mediaTransport: transport)
        await store.connectCamera(cam.id)
        let session = try #require(store.sessions[cam.id])
        let handle = try #require(stationTransport.handlesByHost["192.168.8.120"])
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false))

        // 1. Pre-exit 0x02/0x80 queued ahead of 0x02/0x0C reply (FIFO statusHops) MUST NOT clear uncertainty!
        stationTransport.autoAckPlayback = false
        session.noteMediaPlaybackEntered()
        let tracker = MediaPlaybackReturnTracker(session: session, expectedEpoch: session.connectionGeneration)
        handle.onSend = { seq, frame in
            guard frame.cmdSet == 0x02, frame.cmdId == 0x0C else { return }
            Task { @MainActor in
                // Pre-exit 0x02/0x80 arrives BEFORE the 0x02/0x0C ACK reply (simulating queued statusHops).
                stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false, seq: 20))
                // Now the camera's 0x02/0x0C ACK arrives.
                stationTransport.onFrameByHost["192.168.8.120"]?(Duml.Frame(
                    sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                    flags: 0xC0, cmdSet: 0x02, cmdId: 0x0C, payload: [0x00]
                ))
            }
        }
        let acked = await tracker.exitPlayback()
        #expect(acked)
        #expect(session.isPlaybackExitUncertain)
        #expect(tracker.inPlayback())

        // Now a genuine post-reply 0x02/0x80 arrives -> confirms exit!
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false, seq: 21))
        #expect(!session.isPlaybackExitUncertain)
        #expect(!tracker.inPlayback())

        // Even if live preview recovery reports `.exhausted` (`restored: false`), confirmed playback exit stays clear!
        tracker.completed(restored: false)
        #expect(!session.isPlaybackExitUncertain)

        // 2. If recording telemetry went unknown after playback entry, returning confirmed-stopped telemetry
        // automatically schedules a pending exit-playback recovery so Start Recording is not wedged forever.
        stationTransport.autoAckPlayback = true
        handle.onSend = { seq, frame in
            if frame.cmdSet == 0x02, frame.cmdId == 0x0C {
                Task { @MainActor in
                    stationTransport.onFrameByHost["192.168.8.120"]?(Duml.Frame(
                        sender: Duml.rxCamera, receiver: Duml.senderApp, seq: seq,
                        flags: 0xC0, cmdSet: 0x02, cmdId: 0x0C, payload: [0x00]
                    ))
                    stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false, seq: 31))
                }
            }
        }
        session.noteMediaPlaybackEntered()
        #expect(session.isPlaybackExitUncertain)
        // Fresh confirmed-stopped 0x02/0x80 arrives with no browse holding camera -> triggers recovery exit + confirmation!
        stationTransport.onFrameByHost["192.168.8.120"]?(makeHardeningStatusFrame(recording: false, inPlayback: false, seq: 30))
        try? await hostSleep(for: .milliseconds(60))
        #expect(!session.isPlaybackExitUncertain)

        // 3. While cancelAndDrainForRecording is awaiting active download teardown, new browse/download work is rejected.
        let clip = hardeningClip(camera: cam, sizeBytes: 1024, proxySizeBytes: 256)
        transport.downloadBehavior = { _, _, _, _, _ in
            do {
                try await hostSleep(for: .seconds(5))
                throw MediaOffloadError.transferFailed("unexpected")
            } catch {
                // Simulate non-cancellable URLSession cancel-producing-resumeData latency.
                await Task {
                    try? await hostSleep(for: .milliseconds(80))
                }.value
                throw MediaTransferCancelledError(resumeData: nil, bytesWritten: 0)
            }
        }
        let dlTask = Task { @MainActor in await offload.downloadClip(clip, quality: .proxyLRF) }
        try? await hostSleep(for: .milliseconds(15))

        let drainTask = Task { @MainActor in await offload.cancelAndDrainForRecording() }
        try? await hostSleep(for: .milliseconds(15))
        #expect(offload.recordingBlockReason() != nil)
        let blockedDuringDrain = await offload.downloadClip(clip, quality: .original)
        #expect(blockedDuringDrain == nil)

        await drainTask.value
        _ = await dlTask.value
        #expect(offload.recordingBlockReason() == nil)
    }
}
