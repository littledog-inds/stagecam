import CoreGraphics
import CoreLocation
import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(VideoToolbox)
import VideoToolbox
#endif
#if canImport(UIKit)
import UIKit
#endif
@testable import StageCamKit

// MARK: - Deterministic Test Doubles

@MainActor
private final class PerfTestDJIHandle: DJIDatalinkHandle {
    let host: String
    let commandOwner = DJICommandOwner()
    var isFlowHealthy = true
    var isClosed = false
    var sentFrames: [Duml.Frame] = []
    var onSend: ((UInt16, Duml.Frame) -> Void)?
    private var nextSeq: UInt16 = 0xD000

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

    func metricsSnapshot() -> DJIDatalinkMetrics { DJIDatalinkMetrics() }
    func keepalive() {}
    func close() { isClosed = true }
}

@MainActor
private final class PerfTestDJITransport: DJIStationTransport {
    var handlesByHost: [String: PerfTestDJIHandle] = [:]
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
        let handle = PerfTestDJIHandle(host: host)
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

@MainActor
private final class PerfTestPhoneTransport: PhoneCameraTransport {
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

    let nodeID = UUID()
    var handle: FakeHandle?
    var onData: (@MainActor (Data) -> Void)?

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> { AsyncStream { $0.finish() } }
    func stopBonjourBrowse() {}

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let h = FakeHandle(host: host, port: port)
        self.handle = h
        self.onData = onData
        h.onClosed = { onDisconnect(nil) }
        h.onCommand = { [weak self] cmd in
            guard let self else { return }
            switch cmd {
            case .hello:
                let status = PhoneCameraStatus(
                    nodeID: self.nodeID,
                    deviceName: "Stage iPhone",
                    modelName: "iPhone17,1",
                    osVersion: "26.0",
                    isRecording: true,
                    recordingElapsedSeconds: 45,
                    activeTakeID: UUID(),
                    activeLens: .wide,
                    availableLenses: [PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0)],
                    resolution: .p4K,
                    frameRate: 30,
                    thermalState: .nominal,
                    isPreviewStreaming: true,
                    serverPort: port
                )
                if let wire = try? PhoneCameraFrameCodec.encodeEvent(.welcome(protocolVersion: Int(PhoneCameraProtocol.protocolVersion), status: status)) {
                    onData(wire)
                }
            default:
                break
            }
        }
        return h
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.150", port: PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }
}

@MainActor
private final class MockLTCAudioSession: LTCAudioSessionManaging {
    var activateCount = 0
    var deactivateCount = 0
    var outputRoute = "USB Audio Interface"
    var onEvent: ((String) -> Void)?

    func activateForPlayback() throws {
        activateCount += 1
        onEvent?("activate")
    }

    func deactivateNotifyingOthers() throws {
        deactivateCount += 1
        onEvent?("deactivate")
    }

    func currentOutputRouteDescription() -> String {
        outputRoute
    }
}

@MainActor
private final class MockLocationManagerDriver: LocationManagerDriver {
    var authorizationState: LocationAuthorizationState
    var requestAuthCount = 0
    var startCount = 0
    var stopCount = 0

    init(authorizationState: LocationAuthorizationState = .authorized) {
        self.authorizationState = authorizationState
    }

    func requestWhenInUseAuthorization() {
        requestAuthCount += 1
    }

    func startUpdatingLocation() {
        startCount += 1
    }

    func stopUpdatingLocation() {
        stopCount += 1
    }
}

private final class SpyWarmDecoder: WarmVideoDecoding, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var submittedCount = 0
    private(set) var submittedOffMainThread = false
    private(set) var resetCount = 0

    var onDeliverOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onFirstOutput: (@MainActor @Sendable (Bool) -> Void)?
    var onDecodeError: (@MainActor @Sendable (Int32) -> Void)?

    func setPresenting(_ active: Bool) {}

    func reset() {
        lock.withLock { resetCount += 1 }
    }

    func submit(_ parsed: LiveVideoFrameParser.ParsedAccessUnit) {
        let offMain = !Thread.isMainThread
        lock.withLock {
            submittedCount += 1
            if offMain {
                submittedOffMainThread = true
            }
        }
    }

    var stats: (submitted: Int, offMain: Bool, resets: Int) {
        lock.withLock { (submittedCount, submittedOffMainThread, resetCount) }
    }
}

private final class FailingSaveShowKitStore: ShowKitPersistence, @unchecked Sendable {
    struct SaveFailure: Error, LocalizedError {
        var errorDescription: String? { "Disk full" }
    }

    private let lock = NSLock()
    private var kit: ShowKit
    var shouldFailSave = false
    private(set) var saveCalls = 0

    init(initial: ShowKit = ShowKit()) {
        self.kit = initial
    }

    func load() throws -> ShowKit {
        lock.withLock { kit }
    }

    func save(_ kit: ShowKit) throws {
        try lock.withLock {
            saveCalls += 1
            if shouldFailSave {
                throw SaveFailure()
            }
            self.kit = kit
        }
    }
}

private final class MutablePerfClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ initial: Date) { self.current = initial }
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

private func makePerfStatusFrame(recording: Bool) -> Duml.Frame {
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

private func makeTinyTestCGImage() -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    let context = CGContext(
        data: nil,
        width: 2,
        height: 2,
        bitsPerComponent: 8,
        bytesPerRow: 8,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
    )!
    return context.makeImage()!
}

private func makeHEVCAnnexBKeyframe() -> [UInt8] {
    func nal(_ type: UInt8, payload: [UInt8]) -> [UInt8] {
        [0x00, 0x00, 0x00, 0x01, type << 1, 0x01] + payload
    }
    return nal(32, payload: [0x01, 0x02])
        + nal(33, payload: [0x03, 0x04])
        + nal(34, payload: [0x05, 0x06])
        + nal(19, payload: [0x11, 0x22, 0x33])
}

private func makeSyntheticDecodedImage() -> PhonePreviewDecodedImage {
    let cg = makeTinyTestCGImage()
    #if canImport(UIKit)
    return PhonePreviewDecodedImage(cgImage: cg, uiImage: UIImage(cgImage: cg))
    #else
    return PhonePreviewDecodedImage(cgImage: cg)
    #endif
}

// MARK: - Test Suite

@Suite("Issue #136 Performance, Memory Pressure & Session Hardening", .serialized)
struct PerformanceAndLifecycleTests {

    @Test("Memory warning sheds optional previews, phone JPEG caches, and in-memory logs without stopping recordings or Pocket 3 warm decode")
    @MainActor
    func memoryWarningShedsOptionalCachesWithoutStoppingRecordingsOrWarmDecode() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-memwarn-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let logURL = tempDir.appendingPathComponent("session.log")
        let logStore = SessionLogStore(fileURL: logURL, maxEntries: 300, hydrateFromDisk: false)

        let action6 = KitCamera(
            nickname: "Action 6",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.104",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed],
            inlinePreviewPreferred: true
        )
        let pocket3 = KitCamera(
            nickname: "Pocket 3",
            role: "Piano",
            family: .djiStation,
            modelName: "Osmo Pocket 3",
            lastKnownHost: "192.168.8.102",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let phoneTransport = PerfTestPhoneTransport()
        let phoneCam = KitCamera(
            nickname: "Stage iPhone",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone17,1",
            lastKnownHost: "192.168.8.150",
            phoneNodeID: phoneTransport.nodeID,
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed],
            inlinePreviewPreferred: true
        )

        let djiTransport = PerfTestDJITransport()
        var initialKit = ShowKit(showNetworkSSID: "SHOW", cameras: [action6, pocket3, phoneCam])
        initialKit.preferences.rememberInlinePreviewPerCamera = true

        let store = StageControllerStore(
            transport: djiTransport,
            phoneTransport: phoneTransport,
            persistence: InMemoryShowKitStore(initial: initialKit),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero),
            phoneTiming: .init(keepaliveInterval: .zero),
            activityLog: logStore
        )

        let actionSession = try #require(store.sessions[action6.id])
        let pocket3Session = try #require(store.sessions[pocket3.id])
        let phoneSession = try #require(store.phoneSessions[phoneCam.id])

        await actionSession.connect(explicitHost: "192.168.8.104", allowBLEFallback: false)
        await pocket3Session.connect(explicitHost: "192.168.8.102", allowBLEFallback: false)
        await phoneSession.connect(explicitHost: "192.168.8.150", explicitPort: PhoneCameraProtocol.defaultPort)

        djiTransport.onFrameByHost["192.168.8.104"]?(makePerfStatusFrame(recording: true))
        djiTransport.onFrameByHost["192.168.8.102"]?(makePerfStatusFrame(recording: true))

        #expect(actionSession.telemetry.recording.isConfirmedRecording)
        #expect(pocket3Session.telemetry.recording.isConfirmedRecording)
        #expect(pocket3Session.liveVideo.isWarmDecodingActive)
        #expect(phoneSession.telemetry.recording.isConfirmedRecording)

        // Enable inline previews on Action 6 and Phone Camera Node, and seed a preview JPEG frame.
        #expect(store.setInlinePreviewEnabled(true, for: action6.id))
        #expect(store.setInlinePreviewEnabled(true, for: phoneCam.id))
        let previewFrame = PhonePreviewFrame(
            sequence: 1,
            width: 320,
            height: 180,
            codec: .jpeg,
            data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])
        )
        phoneTransport.onData?(try PhoneCameraFrameCodec.encodePreview(previewFrame))
        #expect(phoneSession.latestPreviewJPEG != nil)

        // Populate 140 log entries on disk and in memory.
        for idx in 0..<140 {
            logStore.append("system", "pre-warning heartbeat #\(idx)", severity: .info)
        }
        logStore.flush()

        let report = store.handleMemoryWarning()

        // Optional inline previews shed transiently without altering persisted preference.
        // (All 3 connected preview-capable cameras default to inline preview on connect.)
        #expect(report.shedInlinePreviewCount == 3)
        #expect(!store.isInlinePreviewEnabled(for: action6.id))
        #expect(!store.isInlinePreviewEnabled(for: pocket3.id))
        #expect(!store.isInlinePreviewEnabled(for: phoneCam.id))
        let savedAction6 = store.kit.cameras.first(where: { $0.id == action6.id })
        #expect(savedAction6?.inlinePreviewPreferred == true)

        // Phone decoded preview cache cleared.
        #expect(report.clearedPhoneCacheCount == 1)
        #expect(phoneSession.latestPreviewJPEG == nil)
        #expect(phoneSession.latestDecodedPreviewCGImage == nil)

        // Pocket 3 warm continuous hardware decoder MUST remain active.
        #expect(report.preservedWarmDecoderCount == 1)
        #expect(pocket3Session.liveVideo.isWarmDecodingActive)

        // In-memory logs trimmed while on-disk session.log keeps full pre-warning history intact.
        #expect(report.trimmedLogEntryCount > 0)
        #expect(logStore.entryCount <= StageControllerStore.memoryWarningRetainedLogEntries + 1)
        let exported = await logStore.sanitizedExportTextAsync()
        #expect(exported.contains("pre-warning heartbeat #0"))
        #expect(exported.contains("memory warning:"))

        // Hard safety rule: ZERO stop-recording commands sent and all links/recordings intact.
        #expect(actionSession.linkStatus.isConnected)
        #expect(pocket3Session.linkStatus.isConnected)
        #expect(phoneSession.linkStatus.isConnected)
        #expect(actionSession.telemetry.recording.isConfirmedRecording)
        #expect(pocket3Session.telemetry.recording.isConfirmedRecording)
        #expect(phoneSession.telemetry.recording.isConfirmedRecording)

        let actionStopFrames = djiTransport.handlesByHost["192.168.8.104"]?.sentFrames.filter {
            $0.cmdSet == 0x02 && $0.cmdId == 0x02 && $0.payload == [0x00]
        } ?? []
        let pocket3StopFrames = djiTransport.handlesByHost["192.168.8.102"]?.sentFrames.filter {
            $0.cmdSet == 0x02 && $0.cmdId == 0x02 && $0.payload == [0x00]
        } ?? []
        let phoneStopCommands = phoneTransport.handle?.sentCommands.filter { cmd in
            if case .stopRecording = cmd { return true }
            return false
        } ?? []
        #expect(actionStopFrames.isEmpty)
        #expect(pocket3StopFrames.isEmpty)
        #expect(phoneStopCommands.isEmpty)

        actionSession.disconnect()
        pocket3Session.disconnect()
        phoneSession.disconnect()
    }

    @Test("Off-main PhonePreviewJPEGDecoder enforces drop-if-busy backpressure and rejects stale generations after reset")
    func offMainPhoneJPEGDecodeBackpressureAndStaleness() async throws {
        final class DecodeProbeBox: @unchecked Sendable {
            private let lock = NSLock()
            let allowDecodeToFinish = DispatchSemaphore(value: 0)
            var startedCount = 0
            var decodedInputs: [UInt8] = []
            var ranOffMain = true
            var deliveredCount = 0

            func recordStart(tag: UInt8, offMain: Bool) {
                lock.withLock {
                    startedCount += 1
                    ranOffMain = ranOffMain && offMain
                    decodedInputs.append(tag)
                }
            }

            func recordDelivery() {
                lock.withLock { deliveredCount += 1 }
            }

            func snapshot() -> (started: Int, inputs: [UInt8], offMain: Bool, delivered: Int) {
                lock.withLock { (startedCount, decodedInputs, ranOffMain, deliveredCount) }
            }
        }

        let probe = DecodeProbeBox()
        let decoder = PhonePreviewJPEGDecoder(
            decodeTransform: { data in
                let isOffMain = !Thread.isMainThread
                let tag = data.first ?? 0
                probe.recordStart(tag: tag, offMain: isOffMain)
                _ = probe.allowDecodeToFinish.wait(timeout: .now() + .seconds(2))
                return makeSyntheticDecodedImage()
            },
            onDecoded: { _, _, _, _ in
                probe.recordDelivery()
            }
        )

        func waitUntil(_ condition: () -> Bool) async {
            for _ in 0..<200 {
                if condition() { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }

        // Frame 1 starts decoding immediately on background queue.
        decoder.enqueue(Data([1]))
        await waitUntil { probe.snapshot().started >= 1 }
        #expect(probe.snapshot().started == 1)

        // Enqueue frames 2, 3, 4, 5 while frame 1 is still decoding: frames 2, 3, 4 MUST be dropped,
        // leaving only frame 5 in the single pending slot.
        _ = decoder.enqueue(Data([2]))
        _ = decoder.enqueue(Data([3]))
        _ = decoder.enqueue(Data([4]))
        let droppedAfterBurst = decoder.enqueue(Data([5]))
        #expect(droppedAfterBurst == 3)

        // Release frame 1, then wait for frame 5 to start and finish.
        probe.allowDecodeToFinish.signal()
        await waitUntil { probe.snapshot().started >= 2 }
        #expect(probe.snapshot().started == 2)
        probe.allowDecodeToFinish.signal()

        await waitUntil { probe.snapshot().delivered >= 2 }
        let snapshotAfterBurst = probe.snapshot()
        #expect(snapshotAfterBurst.inputs == [1, 5])
        #expect(snapshotAfterBurst.offMain == true)
        #expect(snapshotAfterBurst.delivered == 2)

        // Staleness test: start frame 6, reset() while in-flight, then allow decode to finish.
        _ = decoder.enqueue(Data([6]))
        await waitUntil { probe.snapshot().started >= 3 }
        #expect(probe.snapshot().started == 3)
        _ = decoder.reset()
        probe.allowDecodeToFinish.signal()

        try await Task.sleep(for: .milliseconds(50))
        #expect(probe.snapshot().delivered == 2)
    }

    @Test("WarmHardwareVideoDecoder immediately evicts queued payloads on reset and overflow")
    @MainActor
    func warmHardwareDecoderEvictsQueuedPayloadsImmediately() async throws {
        let decoder = WarmHardwareVideoDecoder()
        decoder.setDrainPausedForTesting(true)

        let errorLock = NSLock()
        var receivedError: Int32?
        decoder.onDecodeError = { status in
            errorLock.withLock { receivedError = status }
        }

        let params = LiveVideoFrameParser.ParameterSets(
            codec: .hevc,
            vps: [0x40, 0x01, 0x01],
            sps: [0x42, 0x01, 0x02],
            pps: [0x44, 0x01, 0x03]
        )
        let smallAU = LiveVideoFrameParser.ParsedAccessUnit(
            codec: .hevc,
            parameterSets: params,
            formatChanged: false,
            isKeyframe: true,
            vclNALs: [[UInt8](repeating: 0xAA, count: 1024)]
        )

        for _ in 0..<5 {
            decoder.submit(smallAU)
        }
        #expect(decoder.pendingSubmissionCountForTesting == 5)
        #expect(decoder.pendingByteCountForTesting == 5 * 1024)

        // Reset MUST immediately drop queued payloads (zero retained submissions/bytes).
        decoder.reset()
        #expect(decoder.pendingSubmissionCountForTesting == 0)
        #expect(decoder.pendingByteCountForTesting == 0)

        // Fill up to exact submission limit, then overflow by 1 -> immediate eviction + error notification.
        for _ in 0..<WarmHardwareVideoDecoder.maxPendingSubmissions {
            decoder.submit(smallAU)
        }
        #expect(decoder.pendingSubmissionCountForTesting == WarmHardwareVideoDecoder.maxPendingSubmissions)

        decoder.submit(smallAU)
        #expect(decoder.pendingSubmissionCountForTesting == 0)
        #expect(decoder.pendingByteCountForTesting == 0)

        for _ in 0..<50 {
            if errorLock.withLock({ receivedError != nil }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(errorLock.withLock { receivedError } == kVTVideoDecoderMalfunctionErr)
    }

    @Test("LiveVideoStreamController parses compressed access units strictly off MainActor")
    @MainActor
    func offMainCompressedFrameParsing() async throws {
        let spy = SpyWarmDecoder()
        let controller = LiveVideoStreamController(warmDecoderFactory: { spy })
        controller.startWarmDecoding()

        let keyframe = makeHEVCAnnexBKeyframe()
        var callbackAccepted: Bool?
        controller.ingestAccessUnitOffMain(keyframe, at: .now()) { accepted in
            callbackAccepted = accepted
        }
        controller.flushOffMainParseQueueForTesting()

        for _ in 0..<50 {
            if callbackAccepted != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(callbackAccepted == true)
        #expect(controller.hasLatchedParameterSets)
        #expect(controller.detectedCodec == .hevc)
        #expect(controller.enqueuedFrames == 1)
        #expect(spy.stats.submitted == 1)
        #expect(spy.stats.offMain == true)
    }

    @Test("LTCAudioPlayer distinguishes scheduled vs completed playback, handles interruption/route/reset, and deactivates AVAudioSession")
    @MainActor
    func ltcAudioSessionHardeningLifecycle() throws {
        let baseDate = Date(timeIntervalSince1970: 1_798_000_000)
        let clock = MutablePerfClock(baseDate)
        let coordinator = StageCamAudioSessionCoordinator()
        var events: [String] = []
        let observerToken = coordinator.registerObserver(
            onLTCBegan: { events.append("coord-began") },
            onLTCEnded: { events.append("coord-ended") }
        )
        defer { coordinator.unregisterObserver(observerToken) }

        let mockSession = MockLTCAudioSession()
        mockSession.onEvent = { events.append($0) }
        let player = LTCAudioPlayer(
            audioSession: mockSession,
            audioSessionCoordinator: coordinator,
            dateNow: { clock.now }
        )

        #expect(player.activeOutputRouteDescription == "USB Audio Interface")
        #expect(player.lastChirpDidComplete == false)
        #expect(player.lastChirpCompletedAt == nil)
        #expect(!coordinator.isLTCPlaybackActive)

        let startTC = try SMPTETimecode(hours: 10, minutes: 0, seconds: 0, frames: 0, frameRate: .fps30)
        let endTC = try SMPTETimecode(hours: 10, minutes: 0, seconds: 3, frames: 0, frameRate: .fps30)

        // 1. Interruption stops playback cleanly and deactivates AVAudioSession BEFORE notifying coordinator.
        _ = player.simulateActiveChirpForTesting(
            startTimecode: startTC,
            endTimecode: endTC,
            frameRate: .fps30,
            scheduledAt: baseDate
        )
        #expect(player.isPlaying)
        #expect(coordinator.isLTCPlaybackActive)
        #expect(player.lastChirpScheduledAt == baseDate)
        #expect(player.lastChirpCompletedAt == nil)
        #expect(player.lastChirpPlayedAt == nil)
        #expect(mockSession.activateCount == 1)

        player.handleAudioInterruption()
        #expect(!player.isPlaying)
        #expect(!coordinator.isLTCPlaybackActive)
        #expect(!player.lastChirpDidComplete)
        #expect(player.lastChirpCompletedAt == nil)
        #expect(player.lastError != nil)
        #expect(mockSession.deactivateCount == 1)
        #expect(events == ["coord-began", "activate", "deactivate", "coord-ended"])

        // 2. Route change (unplug) updates visible route, stops playback, and deactivates session.
        events.removeAll()
        _ = player.simulateActiveChirpForTesting(
            startTimecode: startTC,
            endTimecode: endTC,
            frameRate: .fps30,
            scheduledAt: baseDate.addingTimeInterval(5)
        )
        mockSession.outputRoute = "Speaker"
        player.handleAudioRouteChange(reasonDescription: "audio output disconnected", shouldStopPlayback: true)
        #expect(!player.isPlaying)
        #expect(!coordinator.isLTCPlaybackActive)
        #expect(player.activeOutputRouteDescription == "Speaker")
        #expect(!player.lastChirpDidComplete)
        #expect(player.lastError?.contains("audio output changed") == true)
        #expect(mockSession.deactivateCount == 2)
        #expect(events == ["coord-began", "activate", "deactivate", "coord-ended"])

        // 3. Media services reset resets player and deactivates session.
        events.removeAll()
        _ = player.simulateActiveChirpForTesting(
            startTimecode: startTC,
            endTimecode: endTC,
            frameRate: .fps30,
            scheduledAt: baseDate.addingTimeInterval(10)
        )
        player.handleMediaServicesReset()
        #expect(!player.isPlaying)
        #expect(!coordinator.isLTCPlaybackActive)
        #expect(!player.lastChirpDidComplete)
        #expect(player.lastError?.contains("Audio services reset") == true)
        #expect(mockSession.deactivateCount == 3)
        #expect(events == ["coord-began", "activate", "deactivate", "coord-ended"])

        // 4. Clean completion marks lastChirpCompletedAt/lastChirpPlayedAt and deactivates session before coordinator end.
        events.removeAll()
        let token = player.simulateActiveChirpForTesting(
            startTimecode: startTC,
            endTimecode: endTC,
            frameRate: .fps30,
            scheduledAt: baseDate.addingTimeInterval(20)
        )
        let completedDate = baseDate.addingTimeInterval(23)
        clock.now = completedDate
        player.handlePlaybackDidFinish(token: token, succeeded: true, errorDetail: nil)

        #expect(!player.isPlaying)
        #expect(!coordinator.isLTCPlaybackActive)
        #expect(player.lastChirpDidComplete)
        #expect(player.lastChirpCompletedAt == completedDate)
        #expect(player.lastChirpPlayedAt == completedDate)
        #expect(player.lastError == nil)
        #expect(mockSession.deactivateCount == 4)
        #expect(events == ["coord-began", "activate", "deactivate", "coord-ended"])
    }

    @Test("CoreLocationTaggingProvider gates updates strictly to active takes, enforces accuracy/staleness bounds, pauses in background, and surfaces denial")
    @MainActor
    func locationTaggingProviderHardeningLifecycle() {
        let baseDate = Date(timeIntervalSince1970: 1_798_100_000)
        let clock = MutablePerfClock(baseDate)
        var createdDrivers: [MockLocationManagerDriver] = []

        let provider = CoreLocationTaggingProvider(
            driverFactory: { _ in
                let driver = MockLocationManagerDriver(authorizationState: .authorized)
                createdDrivers.append(driver)
                return driver
            },
            dateNow: { clock.now }
        )

        // Opt-out default: ZERO CLLocationManager driver creation.
        #expect(createdDrivers.isEmpty)
        #expect(!provider.isActive)
        #expect(provider.status == .disabled)

        // Opt-in WITHOUT an active take: driver created, but GPS updates MUST stay stopped.
        provider.setEnabled(true)
        #expect(createdDrivers.count == 1)
        let driver = createdDrivers[0]
        #expect(driver.startCount == 0)
        #expect(!provider.isActive)
        #expect(provider.status == .idleWaitingForTake)

        // Starting a take activates GPS updates.
        provider.setTakeActive(true)
        #expect(driver.startCount == 1)
        #expect(provider.isActive)
        #expect(provider.status == .active)

        var emittedSamples: [LocationSample] = []
        provider.onSample = { emittedSamples.append($0) }

        // Accuracy > 100m rejected; negative accuracy rejected; stale (> 60s) rejected; pre-consent rejected.
        clock.now = baseDate.addingTimeInterval(10)
        #expect(!provider.ingestLocationFix(
            timestampUTC: clock.now,
            latitude: 37.33,
            longitude: -122.03,
            horizontalAccuracyMeters: 150.0
        ))
        #expect(!provider.ingestLocationFix(
            timestampUTC: clock.now,
            latitude: 37.33,
            longitude: -122.03,
            horizontalAccuracyMeters: -5.0
        ))
        #expect(!provider.ingestLocationFix(
            timestampUTC: baseDate.addingTimeInterval(-70),
            latitude: 37.33,
            longitude: -122.03,
            horizontalAccuracyMeters: 10.0
        ))
        #expect(!provider.ingestLocationFix(
            timestampUTC: baseDate.addingTimeInterval(-5),
            latitude: 37.33,
            longitude: -122.03,
            horizontalAccuracyMeters: 10.0
        ))
        #expect(emittedSamples.isEmpty)

        // Fresh accurate fix accepted.
        #expect(provider.ingestLocationFix(
            timestampUTC: clock.now,
            latitude: 37.3318,
            longitude: -122.0312,
            horizontalAccuracyMeters: 12.0
        ))
        #expect(emittedSamples.count == 1)
        #expect(provider.latestSample != nil)

        // Backgrounding pauses GPS; returning to foreground resumes while take is active.
        provider.setAppInBackground(true)
        #expect(!provider.isActive)
        #expect(driver.stopCount >= 1)
        provider.setAppInBackground(false)
        #expect(provider.isActive)
        #expect(driver.startCount == 2)

        // Ending the take immediately stops GPS and clears take-bound sample.
        provider.setTakeActive(false)
        #expect(!provider.isActive)
        #expect(provider.latestSample == nil)
        #expect(provider.status == .idleWaitingForTake)

        // Authorization denial surfaces a clear warning and keeps GPS stopped.
        driver.authorizationState = .denied
        provider.handleAuthorizationChange(.denied)
        #expect(!provider.isActive)
        #expect(provider.status.warningMessage != nil)

        // Opt-out disables completely.
        provider.setEnabled(false)
        #expect(!provider.isActive)
        #expect(provider.status == .disabled)
        #expect(provider.latestSample == nil)
    }

    @Test("StageCamPersistenceActor serializes off-main persistence, debounced showTitle rolls back on failure, and role switch suspends controller previews safely")
    @MainActor
    func persistenceActorShowTitleRollbackAndRoleSwitchSuspension() async throws {
        let failingKitStore = FailingSaveShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW"))
        let sidecarStore = InMemoryShowTakeSidecarStore()
        let secretStore = InMemorySecretStore()
        let actor = StageCamPersistenceActor(
            kitStore: failingKitStore,
            sidecarStore: sidecarStore,
            secretStore: secretStore
        )

        // Verify actor round-trips secrets & kit cleanly.
        try await actor.writeSecret("top-secret-pass", account: "test-account")
        let loadedSecret = try await actor.readSecret(account: "test-account")
        #expect(loadedSecret == "top-secret-pass")

        let cam = KitCamera(
            nickname: "Action 6",
            role: "Wide",
            family: .djiStation,
            modelName: "Osmo Action 6",
            lastKnownHost: "192.168.8.104",
            capabilities: [.startStopRecording: .confirmed, .recordingState: .confirmed]
        )
        let kitStore = FailingSaveShowKitStore(initial: ShowKit(showNetworkSSID: "SHOW", cameras: [cam]))
        let djiTransport = PerfTestDJITransport()
        let store = StageControllerStore(
            transport: djiTransport,
            persistence: kitStore,
            secrets: secretStore,
            takeSidecars: sidecarStore,
            locationProvider: NullLocationTaggingProvider(),
            timing: .init(retransmitDelay: .zero, keepaliveInterval: .zero)
        )

        // Async show-title save succeeds and persists through StageCamPersistenceActor.
        let savedOK = await store.updateShowTitleAsync("Spring Gala 2026")
        #expect(savedOK)
        #expect(store.kit.preferences.showTitle == "Spring Gala 2026")
        #expect(try kitStore.load().preferences.showTitle == "Spring Gala 2026")

        // Failed async save rolls back cleanly.
        kitStore.shouldFailSave = true
        let failedOK = await store.updateShowTitleAsync("Unsaved Title")
        #expect(!failedOK)
        #expect(store.kit.preferences.showTitle == "Spring Gala 2026")
        #expect(store.lastError != nil)

        // Role switch from Controller -> Camera Node suspends Woodstock & inline previews without stopping recording.
        let session = try #require(store.sessions[cam.id])
        await session.connect(explicitHost: "192.168.8.104", allowBLEFallback: false)
        djiTransport.onFrameByHost["192.168.8.104"]?(makePerfStatusFrame(recording: true))

        store.setWoodstockPreviewActive(true)
        #expect(store.setInlinePreviewEnabled(true, for: cam.id))
        #expect(store.isWoodstockPreviewActive)
        #expect(store.isInlinePreviewEnabled(for: cam.id))

        store.suspendControllerPreviewsForRoleSwitch()
        #expect(!store.isWoodstockPreviewActive)
        #expect(!store.isInlinePreviewEnabled(for: cam.id))
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording.isConfirmedRecording)

        let stopFrames = djiTransport.handlesByHost["192.168.8.104"]?.sentFrames.filter {
            $0.cmdSet == 0x02 && $0.cmdId == 0x02 && $0.payload == [0x00]
        } ?? []
        #expect(stopFrames.isEmpty)

        session.disconnect()
    }
}
