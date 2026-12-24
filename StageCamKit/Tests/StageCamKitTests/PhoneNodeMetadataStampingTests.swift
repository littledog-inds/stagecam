import Foundation
import OpenCineCore
import OpenCineDJI
import Testing
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
@testable import StageCamKit

// MARK: - Headless-CI-Safe Uncompressed 32BGRA Fixture Helper (Zero VideoToolbox XPC)

#if canImport(AVFoundation) && canImport(CoreMedia) && canImport(CoreVideo)
private enum PhoneNodeTestMovieFactory {
    static func makeTempDir(prefix: String = "stagecam-phone-node-meta") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private final class SendableBox<Value>: @unchecked Sendable {
        let value: Value
        init(_ value: Value) { self.value = value }
    }

    private final class LockedError: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Error?
        var error: Error? { lock.withLock { stored } }
        func set(_ err: Error) {
            lock.withLock {
                if stored == nil { stored = err }
            }
        }
    }

    static func writeUncompressedBGRAMovie(
        to url: URL,
        frameCount: Int = 60,
        fps: Int32 = 30
    ) async throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let width: Int32 = 32
        let height: Int32 = 32
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        var fmtDesc: CMVideoFormatDescription?
        let fmtStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: width,
            height: height,
            extensions: extensions as CFDictionary,
            formatDescriptionOut: &fmtDesc
        )
        guard fmtStatus == noErr, let fmtDesc else {
            throw NSError(domain: "PhoneNodeTestMovieFactory", code: Int(fmtStatus))
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // CRITICAL: `outputSettings: nil` avoids VideoToolbox XPC hangs on headless macOS CI.
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: fmtDesc)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw NSError(domain: "PhoneNodeTestMovieFactory", code: -1)
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "PhoneNodeTestMovieFactory", code: -2)
        }
        writer.startSession(atSourceTime: .zero)

        let bytesPerRow = Int(width) * 4
        let frameByteCount = bytesPerRow * Int(height)
        let frameDuration = CMTime(value: 1, timescale: fps)

        var samples: [CMSampleBuffer] = []
        samples.reserveCapacity(frameCount)
        for index in 0..<frameCount {
            var raw = Data(count: frameByteCount)
            raw[0] = UInt8(index & 0xFF)
            raw[1] = 0x80
            raw[2] = 0x40
            raw[3] = 0xFF

            var blockBuffer: CMBlockBuffer?
            let bStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: frameByteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: frameByteCount,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &blockBuffer
            )
            guard bStatus == kCMBlockBufferNoErr, let blockBuffer else {
                throw NSError(domain: "PhoneNodeTestMovieFactory", code: Int(bStatus))
            }
            _ = raw.withUnsafeBytes { ptr in
                CMBlockBufferReplaceDataBytes(
                    with: ptr.baseAddress!,
                    blockBuffer: blockBuffer,
                    offsetIntoDestination: 0,
                    dataLength: frameByteCount
                )
            }
            var timing = CMSampleTimingInfo(
                duration: frameDuration,
                presentationTimeStamp: CMTime(value: Int64(index), timescale: fps),
                decodeTimeStamp: .invalid
            )
            var sampleSize = frameByteCount
            var sampleBuffer: CMSampleBuffer?
            let sbStatus = CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuffer,
                dataReady: true,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: fmtDesc,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 1,
                sampleSizeArray: &sampleSize,
                sampleBufferOut: &sampleBuffer
            )
            guard sbStatus == noErr, let sampleBuffer else {
                throw NSError(domain: "PhoneNodeTestMovieFactory", code: Int(sbStatus))
            }
            samples.append(sampleBuffer)
        }

        // Pump via `requestMediaDataWhenReady(on:)` off Swift's cooperative thread pool with
        // explicit `writer.status == .writing`, cancellation, and bounded-deadline guards so
        // stalled writers or cancelled tests always resume the continuation exactly once.
        let writerBox = SendableBox(writer)
        let inputBox = SendableBox(input)
        let samplesBox = SendableBox(samples)
        let pumpError = LockedError()
        let pumpQueue = DispatchQueue(label: "stagecam.test.phone-node-bgra-writer", qos: .utility)

        final class PumpState: @unchecked Sendable {
            var index = 0
            var finished = false
            var continuation: CheckedContinuation<Void, Never>?
        }
        let state = PumpState()
        let finishOnPumpQueue: @Sendable (Error?) -> Void = { err in
            pumpQueue.async {
                if let err { pumpError.set(err) }
                guard !state.finished else { return }
                state.finished = true
                inputBox.value.markAsFinished()
                let cont = state.continuation
                state.continuation = nil
                cont?.resume()
            }
        }
        let deadlineItem = DispatchWorkItem {
            if !state.finished {
                pumpError.set(
                    writerBox.value.error
                        ?? NSError(domain: "PhoneNodeTestMovieFactory", code: -6, userInfo: [
                            NSLocalizedDescriptionKey: "AVAssetWriter stalled waiting for readiness.",
                        ])
                )
                state.finished = true
                inputBox.value.markAsFinished()
                let cont = state.continuation
                state.continuation = nil
                cont?.resume()
            }
        }
        pumpQueue.asyncAfter(deadline: .now() + .seconds(15), execute: deadlineItem)
        defer { deadlineItem.cancel() }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                pumpQueue.async {
                    if state.finished {
                        continuation.resume()
                        return
                    }
                    if Task.isCancelled {
                        pumpError.set(CancellationError())
                        state.finished = true
                        inputBox.value.markAsFinished()
                        continuation.resume()
                        return
                    }
                    state.continuation = continuation
                    inputBox.value.requestMediaDataWhenReady(on: pumpQueue) {
                        guard !state.finished else { return }
                        let writer = writerBox.value
                        let input = inputBox.value
                        let samples = samplesBox.value
                        while input.isReadyForMoreMediaData {
                            if writer.status != .writing {
                                pumpError.set(writer.error ?? NSError(domain: "PhoneNodeTestMovieFactory", code: -4))
                                state.finished = true
                                input.markAsFinished()
                                let cont = state.continuation
                                state.continuation = nil
                                cont?.resume()
                                return
                            }
                            if state.index < samples.count {
                                let ok = input.append(samples[state.index])
                                state.index += 1
                                if !ok {
                                    pumpError.set(writer.error ?? NSError(domain: "PhoneNodeTestMovieFactory", code: -5))
                                    state.finished = true
                                    input.markAsFinished()
                                    let cont = state.continuation
                                    state.continuation = nil
                                    cont?.resume()
                                    return
                                }
                            } else {
                                state.finished = true
                                input.markAsFinished()
                                let cont = state.continuation
                                state.continuation = nil
                                cont?.resume()
                                return
                            }
                        }
                        if writer.status != .writing && !state.finished {
                            pumpError.set(writer.error ?? NSError(domain: "PhoneNodeTestMovieFactory", code: -4))
                            state.finished = true
                            input.markAsFinished()
                            let cont = state.continuation
                            state.continuation = nil
                            cont?.resume()
                        }
                    }
                }
            }
        } onCancel: {
            finishOnPumpQueue(CancellationError())
        }

        if let err = pumpError.error {
            writer.cancelWriting()
            throw err
        }
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "PhoneNodeTestMovieFactory", code: -3)
        }
    }
}
#endif

// MARK: - Loopback Fakes for Metadata Protocol Extension Tests

@MainActor
private final class MetadataLoopbackBackend: PhoneCameraNodeBackend {
    let nodeID = UUID()
    var advertisesMetadataExtension: Bool = true
    var isRecording = false
    var activeTakeID: UUID?
    var receivedStartTakeContexts: [PhoneNodeTakeContext?] = []
    var receivedStopClockObservations: [PhoneClockObservation?] = []
    var syncedTakeContexts: [PhoneNodeTakeContext] = []
    var cueJournal = PhoneNodeCueJournal()
    var recordedClockObservations: [PhoneClockObservation] = []

    func currentStatus(serverPort: UInt16) -> PhoneCameraStatus {
        PhoneCameraStatus(
            nodeID: nodeID,
            deviceName: "Stage iPhone 17 Pro",
            modelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            isRecording: isRecording,
            recordingElapsedSeconds: isRecording ? 5 : nil,
            activeTakeID: activeTakeID,
            activeLens: .wide,
            availableLenses: [
                PhoneLensDescriptor(lens: .ultraWide, displayLabel: "0.5x", zoomFactor: 0.5, focalLengthEquivalentMm: 13),
                PhoneLensDescriptor(lens: .wide, displayLabel: "1x", zoomFactor: 1.0, focalLengthEquivalentMm: 24),
                PhoneLensDescriptor(lens: .telephoto, displayLabel: "5x", zoomFactor: 5.0, focalLengthEquivalentMm: 120),
            ],
            resolution: .p4K,
            frameRate: 30,
            movieFragmentIntervalSeconds: 2.0,
            batteryPercent: 90,
            isCharging: true,
            thermalState: .nominal,
            serverPort: serverPort,
            platform: .ios,
            containerFormat: "mov",
            videoCodec: "hevc",
            isAudioAvailable: true,
            metadataExtensionVersion: advertisesMetadataExtension ? PhoneCameraProtocol.metadataExtensionVersion : nil,
            optics: PhoneNodeOpticsSnapshot(
                lens: .wide,
                zoomFactor: 1.0,
                nominalFocalLengthIn35mmFilm: 24.0,
                videoFieldOfViewDegrees: 69.4,
                lensApertureFNumber: 1.78,
                colorSpace: "P3_D65",
                colorPrimaries: "P3_D65",
                transferFunction: "ITU_R_709_2",
                videoCodec: "hevc"
            ),
            audioRoute: PhoneNodeAudioRouteSnapshot(
                portType: "USBAudio",
                portName: "Zoom F3 USB",
                channelCount: 2,
                sampleRateHz: 48_000
            )
        )
    }

    func startRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        await startRecording(takeContext: nil)
    }

    func startRecording(takeContext: PhoneNodeTakeContext?) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        receivedStartTakeContexts.append(takeContext)
        isRecording = true
        activeTakeID = UUID()
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func stopRecording() async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        await stopRecording(clockObservation: nil)
    }

    func stopRecording(clockObservation: PhoneClockObservation?) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        receivedStopClockObservations.append(clockObservation)
        isRecording = false
        activeTakeID = nil
        return .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func selectLens(_ lens: PhoneCameraLens) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setFormat(resolution: PresetResolution, frameRate: Int) async -> Result<PhoneCameraStatus, PhoneCameraBackendError> {
        .success(currentStatus(serverPort: PhoneCameraProtocol.defaultPort))
    }

    func setPreviewStreaming(enabled: Bool, maxFPS: Int, maxWidth: Int, jpegQuality: Double) {}

    func applyTakeContext(_ takeContext: PhoneNodeTakeContext, cues: [PhoneNodeCuePayload], expectedTakeID: UUID?) {
        if let expectedTakeID, activeTakeID != expectedTakeID { return }
        syncedTakeContexts.append(takeContext)
        _ = cueJournal.reconcile(cues)
    }

    func recordLiveCue(_ cue: PhoneNodeCuePayload, expectedTakeID: UUID?) {
        if let expectedTakeID, activeTakeID != expectedTakeID { return }
        _ = cueJournal.upsert(cue)
    }

    func recordClockSyncObservation(_ observation: PhoneClockObservation, expectedTakeID: UUID?) {
        if let expectedTakeID, activeTakeID != expectedTakeID { return }
        recordedClockObservations.append(observation)
    }
}

@MainActor
private final class MetaLoopbackServerClientHandle: PhoneCameraServerClientHandle {
    let clientID = UUID()
    let remoteDescription = "192.168.8.175:51001"
    var isClosed = false
    var onDeliverToController: ((Data) -> Void)?
    var onControllerSideClosed: (() -> Void)?

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        onDeliverToController?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onControllerSideClosed?()
    }
}

@MainActor
private final class MetaLoopbackControllerHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    var isClosed = false
    var sentCommands: [PhoneCameraCommand] = []
    private var decoder = PhoneCameraFrameDecoder()
    var onDeliverToServer: ((Data) -> Void)?
    var onServerSideClosed: (() -> Void)?
    var onDisconnectCallback: (@MainActor (String?) -> Void)?

    init(host: String, port: UInt16) {
        self.resolvedHost = host
        self.resolvedPort = port
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        if let frames = try? decoder.append(data) {
            for frame in frames {
                if case .controlJSON(let payload) = frame,
                   let cmd = try? PhoneCameraFrameCodec.decodeCommand(payload)
                {
                    sentCommands.append(cmd)
                }
            }
        }
        onDeliverToServer?(data)
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        onServerSideClosed?()
    }

    func simulateDrop() {
        guard !isClosed else { return }
        isClosed = true
        onServerSideClosed?()
        onDisconnectCallback?("Simulated Wi-Fi drop")
    }
}

@MainActor
private final class MetaLoopbackFabric: PhoneCameraServerTransport, PhoneCameraTransport {
    var listeningPort: UInt16?
    private var onClientConnected: (@MainActor (
        any PhoneCameraServerClientHandle,
        @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
    ) -> Void)?
    private(set) var lastControllerHandle: MetaLoopbackControllerHandle?
    private(set) var serverClosedCount: Int = 0

    func startListening(
        preferredPort: UInt16?,
        bonjourServiceName: String,
        txtRecord: [String: String],
        onStateChange: @escaping @MainActor (PhoneCameraListenerState) -> Void,
        onClientConnected: @escaping @MainActor (
            any PhoneCameraServerClientHandle,
            @escaping @MainActor (@escaping @MainActor (Data) -> Void, @escaping @MainActor () -> Void) -> Void
        ) -> Void
    ) throws -> UInt16 {
        let port = preferredPort ?? PhoneCameraProtocol.defaultPort
        self.listeningPort = port
        self.onClientConnected = onClientConnected
        onStateChange(.ready(port: port))
        return port
    }

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> {
        AsyncStream { $0.finish() }
    }

    func stopBonjourBrowse() {}

    func stopListening() {
        listeningPort = nil
        onClientConnected = nil
    }

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        guard let accept = onClientConnected else {
            throw PhoneCameraTransportError.connectionFailed("Server not listening")
        }
        let clientHandle = MetaLoopbackControllerHandle(host: host, port: port)
        let serverHandle = MetaLoopbackServerClientHandle()
        clientHandle.onDisconnectCallback = onDisconnect
        lastControllerHandle = clientHandle

        var serverOnData: (@MainActor (Data) -> Void)?
        var serverOnClose: (@MainActor () -> Void)?

        serverHandle.onDeliverToController = { [weak clientHandle] data in
            Task { @MainActor in
                guard let clientHandle, !clientHandle.isClosed else { return }
                onData(data)
            }
        }
        serverHandle.onControllerSideClosed = { [weak clientHandle] in
            Task { @MainActor in
                guard let clientHandle, !clientHandle.isClosed else { return }
                clientHandle.isClosed = true
                onDisconnect("Closed by server")
            }
        }

        accept(serverHandle) { onChunk, onClosed in
            serverOnData = onChunk
            serverOnClose = onClosed
        }

        clientHandle.onDeliverToServer = { [weak serverHandle] data in
            Task { @MainActor in
                guard let serverHandle, !serverHandle.isClosed else { return }
                serverOnData?(data)
            }
        }
        clientHandle.onServerSideClosed = { [weak self, weak serverHandle] in
            Task { @MainActor in
                guard let serverHandle, !serverHandle.isClosed else { return }
                serverHandle.isClosed = true
                serverOnClose?()
                self?.serverClosedCount += 1
            }
        }

        return clientHandle
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(host: "192.168.8.176", port: listeningPort ?? PhoneCameraProtocol.defaultPort, onData: onData, onDisconnect: onDisconnect)
    }
}

@MainActor
private final class MetaTestNoopDJITransport: DJIStationTransport {
    func localStationAddress() -> String? { "192.168.8.175" }
    func discoverCandidateHosts(excluding: Set<String>) async throws -> [String] { [] }
    func probeHost(_ host: String) async -> Bool { false }
    func openDatalink(
        host: String,
        model: CameraModel,
        expectedIdentity: Data?,
        onFrame: @escaping @MainActor (Duml.Frame) -> Void
    ) async throws -> any DJIDatalinkHandle {
        throw PhoneCameraTransportError.transportUnavailable
    }
    func scanBLE() -> AsyncStream<DJIBLEScanEvent> { AsyncStream { $0.finish() } }
    func stopBLEScan() {}
    func commissionToStation(
        camera: DJIDiscoveredCamera,
        ssid: String,
        password: String,
        excludingHosts: Set<String>,
        progress: @escaping @MainActor @Sendable (String) -> Void
    ) async throws -> DJICommissionResult {
        DJICommissionResult(verifiedHost: nil, stationIdentity: Data())
    }
    func restoreAccessPoint(bleIdentifier: UUID, name: String, modelId: Int?) async -> Bool { true }
}

@MainActor
private func waitFor(_ condition: @MainActor () -> Bool, timeoutMs: Int = 1500) async -> Bool {
    let steps = max(1, timeoutMs / 10)
    for _ in 0..<steps {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

// MARK: - Issue #168 Test Suite

@Suite("iPhone Camera Node Native Metadata, startPTS, Optics & Post-Stop Stamping (#168)", .serialized)
struct PhoneNodeMetadataStampingTests {

    // MARK: 1. Versioned Optional LAN Protocol Backwards Compatibility

    @Test("Legacy v1 JSON payloads decode cleanly and malformed optional metadata never blocks startRecording or stopRecording")
    func protocolBackwardsCompatibilityAndFaultIsolation() throws {
        let reqID = UUID()
        // Legacy controller sending v1 startRecording without takeContext.
        let legacyStartJSON = Data(#"{"type":"startRecording","requestID":"\#(reqID.uuidString)"}"#.utf8)
        let decodedStart = try PhoneCameraFrameCodec.decodeCommand(legacyStartJSON)
        #expect(decodedStart == .startRecording(requestID: reqID, requireStopped: false, takeContext: nil))

        // Corrupted takeContext inside startRecording MUST NOT fail decoding or delay recording!
        let badContextStartJSON = Data(#"{"type":"startRecording","requestID":"\#(reqID.uuidString)","takeContext":{"takeNumber":"not-an-int","metadataPolicy":123}}"#.utf8)
        let resilientStart = try PhoneCameraFrameCodec.decodeCommand(badContextStartJSON)
        #expect(resilientStart == .startRecording(requestID: reqID, requireStopped: false, takeContext: nil))

        // Corrupted clockObservation inside stopRecording MUST NOT fail decoding or block stopping!
        let badStopJSON = Data(#"{"type":"stopRecording","requestID":"\#(reqID.uuidString)","clockObservation":{"offsetMs":"bad"}}"#.utf8)
        let resilientStop = try PhoneCameraFrameCodec.decodeCommand(badStopJSON)
        #expect(resilientStop == .stopRecording(requestID: reqID, expectedTakeID: nil, clockObservation: nil))

        // Legacy v1 status JSON without metadataExtensionVersion/optics/audioRoute decodes cleanly.
        let nodeID = UUID()
        let legacyStatusJSON = Data("""
        {
            "type": "status",
            "status": {
                "nodeID": "\(nodeID.uuidString)",
                "deviceName": "Legacy iPhone",
                "modelName": "iPhone16,2",
                "osVersion": "iOS 18.0",
                "isRecording": false,
                "activeLens": "wide",
                "availableLenses": [{"lens": "wide", "displayLabel": "1x", "zoomFactor": 1.0}],
                "resolution": "4K",
                "frameRate": 30,
                "movieFragmentIntervalSeconds": 2.0,
                "thermalState": "nominal",
                "isPreviewStreaming": false,
                "serverPort": 47812
            }
        }
        """.utf8)
        let decodedEvent = try PhoneCameraFrameCodec.decodeEvent(legacyStatusJSON)
        guard case .status(let status) = decodedEvent else {
            Issue.record("Expected .status event")
            return
        }
        #expect(status.nodeID == nodeID)
        #expect(status.metadataExtensionVersion == nil)
        #expect(status.optics == nil)
        #expect(status.audioRoute == nil)
    }

    @Test("Legacy node (without metadataExtensionVersion) never receives extension commands and records normally")
    @MainActor
    func legacyNodeInteroperability() async throws {
        let backend = MetadataLoopbackBackend()
        backend.advertisesMetadataExtension = false
        let fabric = MetaLoopbackFabric()
        let server = PhoneCameraServer(transport: fabric, backend: backend, telemetryInterval: .seconds(60))
        #expect(server.start(preferredPort: 47891))
        defer { server.stop() }

        let cam = KitCamera(
            nickname: "Legacy iPhone",
            role: "Side",
            family: .iPhoneCamera,
            modelName: "iPhone16,2",
            lastKnownHost: "192.168.8.176",
            lastKnownPort: 47891
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: fabric,
            timing: PhoneCameraSession.TimingPolicy(keepaliveInterval: .zero)
        )
        defer { session.disconnect() }
        session.takeContextProvider = {
            PhoneNodeTakeContext(showTitle: "Legacy Show", takeNumber: 3, cameraAlias: "CAM-B")
        }

        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.remoteMetadataExtensionVersion == nil)

        let startOutcome = await session.startRecording()
        #expect(startOutcome == .confirmed)
        #expect(backend.receivedStartTakeContexts == [nil])

        // Live cue relay to a legacy node is a safe no-op (never errors or drops connection).
        await session.sendLiveCue(PhoneNodeCuePayload(cueType: .segment, label: "Song 1", timestampUTC: Date()))
        #expect(backend.cueJournal.isEmpty)
        #expect(session.linkStatus.isConnected)

        let stopOutcome = await session.stopRecording()
        #expect(stopOutcome == .confirmed)
        #expect(backend.receivedStopClockObservations == [nil])
        session.disconnect()
    }

    @Test("Metadata-capable node receives takeContext, Start/Stop clock observations, and reconciles idempotent UUID cues across Wi-Fi drop")
    @MainActor
    func metadataCapableNodeStartCueReconnectAndStop() async throws {
        let backend = MetadataLoopbackBackend()
        backend.advertisesMetadataExtension = true
        let fabric = MetaLoopbackFabric()
        let server = PhoneCameraServer(transport: fabric, backend: backend, telemetryInterval: .seconds(60))
        #expect(server.start(preferredPort: 47892))
        defer { server.stop() }

        let showID = UUID()
        let cue1ID = UUID()
        let cue2ID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        @MainActor
        final class ReconnectBox {
            var cues: [PhoneNodeCuePayload] = []
            var expectedTakeID: UUID?
        }
        let reconnectBox = ReconnectBox()

        let cam = KitCamera(
            nickname: "Stage Left iPhone",
            role: "Stage Left",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.176",
            lastKnownPort: 47892
        )
        let session = PhoneCameraSession(
            camera: cam,
            transport: fabric,
            timing: PhoneCameraSession.TimingPolicy(
                keepaliveInterval: .zero,
                reconnectDelays: [.milliseconds(20)]
            )
        )
        defer { session.disconnect() }
        let takeContext = PhoneNodeTakeContext(
            showID: showID,
            showTitle: "Winter Recital",
            takeNumber: 4,
            scene: "Act 2",
            cameraAlias: "CAM-A",
            cameraNickname: "Stage Left iPhone",
            cameraRole: "Stage Left"
        )
        session.takeContextProvider = { takeContext }
        session.reconnectTakeReconciliationProvider = { liveTakeID in
            guard let expected = reconnectBox.expectedTakeID, liveTakeID == expected else { return nil }
            return (takeContext, reconnectBox.cues)
        }

        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.remoteMetadataExtensionVersion == PhoneCameraProtocol.metadataExtensionVersion)
        #expect(session.reportedOptics?.nominalFocalLengthIn35mmFilm == 24.0)
        #expect(session.reportedAudioRoute?.isExternalInterface == true)

        // Wait for automatic initial clock sync ping/pong to establish clockSyncEstimate.
        let clockSynced = await waitFor { session.clockSyncEstimate != nil }
        #expect(clockSynced)

        // Start recording: delivers takeContext + Start clock observation.
        #expect(await session.startRecording() == .confirmed)
        reconnectBox.expectedTakeID = session.activeTakeID
        let receivedStart = try #require(backend.receivedStartTakeContexts.first ?? nil)
        #expect(receivedStart.showID == showID)
        #expect(receivedStart.showTitle == "Winter Recital")
        #expect(receivedStart.takeNumber == 4)
        #expect(receivedStart.scene == "Act 2")
        #expect(receivedStart.cameraAlias == "CAM-A")
        #expect(receivedStart.startClockObservation?.phase == .start)

        // Relay cue 1 live while connected.
        let cue1 = PhoneNodeCuePayload(id: cue1ID, cueType: .segment, label: "Opening Song", timestampUTC: t0.addingTimeInterval(10))
        reconnectBox.cues.append(cue1)
        await session.sendLiveCue(cue1)
        let gotCue1 = await waitFor { backend.cueJournal.count == 1 }
        #expect(gotCue1)

        // Simulate Wi-Fi drop mid-take while operator taps cue 2 offline!
        let cue2 = PhoneNodeCuePayload(id: cue2ID, cueType: .highlight, label: "Drum Solo", timestampUTC: t0.addingTimeInterval(25))
        reconnectBox.cues.append(cue2)
        let closedBefore = fabric.serverClosedCount
        fabric.lastControllerHandle?.simulateDrop()

        // Wait for the server to actually process the disconnect before asserting recording safety!
        let serverObservedDrop = await waitFor { fabric.serverClosedCount > closedBefore }
        #expect(serverObservedDrop)
        // Recording on node MUST remain untouched across the Wi-Fi drop!
        #expect(backend.isRecording == true)

        // Wait for automatic reconnect and idempotent cue reconciliation.
        let reconnectedAndReconciled = await waitFor({
            session.linkStatus.isConnected && backend.cueJournal.count == 2
        }, timeoutMs: 2000)
        #expect(reconnectedAndReconciled)
        #expect(backend.cueJournal.orderedCues.map(\.id) == [cue1ID, cue2ID])
        // Reconnect sync must classify clock estimates as `.periodic` (never overwriting original `.start`).
        #expect(backend.syncedTakeContexts.last?.startClockObservation?.phase != .start)

        // Re-sending cue 1 again MUST remain idempotent (still 2 total, zero duplicates).
        await session.sendLiveCue(cue1)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(backend.cueJournal.count == 2)

        // If the phone starts a new take with a different takeID while offline, stale expectedTakeID MUST be ignored!
        let staleTakeID = try #require(session.activeTakeID)
        backend.activeTakeID = UUID()
        let staleCue = PhoneNodeCuePayload(cueType: .mark, label: "Stale Take Cue", timestampUTC: t0.addingTimeInterval(30))
        await session.sendLiveCue(staleCue, expectedTakeID: staleTakeID)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(backend.cueJournal.count == 2)
        // Refresh status so controller observes the new live take ID cleanly before stopping.
        _ = await session.refreshStatus()

        // Re-establish clock sync after reconnect and stop recording: delivers Stop clock observation.
        await session.sendClockSyncPing()
        let resyncedClock = await waitFor { session.clockSyncEstimate != nil }
        #expect(resyncedClock)

        #expect(await session.stopRecording() == .confirmed)
        let receivedStopObs = try #require(backend.receivedStopClockObservations.first ?? nil)
        #expect(receivedStopObs.phase == .stop)
        session.disconnect()
    }

    // MARK: 2. Real Device Optics, Color & Audio Route (Zero Hardcoded 3.0 Telephoto)

    @Test("PhoneNodeOpticsCalculator derives real zoom ratios from nominalFocalLengthIn35mmFilm and videoFieldOfView without hardcoded 3.0")
    func realDeviceOpticsCalculatorAndFeatureProfileCoordination() {
        // 5x Tetraprism iPhone Pro Max: 13mm UW, 24mm Wide, 120mm Tele -> 0.5x, 1x, 5x (NOT 3x!).
        let proMaxLenses = PhoneNodeOpticsCalculator.buildLensDescriptors(from: [
            PhoneNodeOpticsMeasurement(lens: .ultraWide, nominalFocalLengthIn35mmFilm: 13.0, videoFieldOfViewDegrees: 112.0),
            PhoneNodeOpticsMeasurement(lens: .wide, nominalFocalLengthIn35mmFilm: 24.0, videoFieldOfViewDegrees: 69.4),
            PhoneNodeOpticsMeasurement(lens: .telephoto, nominalFocalLengthIn35mmFilm: 120.0, videoFieldOfViewDegrees: 19.6),
        ])
        #expect(proMaxLenses.count == 3)
        #expect(proMaxLenses[0].displayLabel == "0.5x")
        #expect(proMaxLenses[0].focalLengthEquivalentMm == 13)
        #expect(proMaxLenses[1].displayLabel == "1x")
        #expect(proMaxLenses[1].focalLengthEquivalentMm == 24)
        #expect(proMaxLenses[2].zoomFactor == 5.0)
        #expect(proMaxLenses[2].displayLabel == "5x")
        #expect(proMaxLenses[2].focalLengthEquivalentMm == 120)
        #expect(proMaxLenses[2].videoFieldOfViewDegrees == 19.6)

        // Coordinate with CameraFeatureProfile (#160): live probe reflects 5x / 120mm without hardcoded 3x.
        let cam = KitCamera(nickname: "iPhone Pro", role: "Center", family: .iPhoneCamera, modelName: "iPhone18,2")
        let profile = CameraFeatureProfile.resolve(
            camera: cam,
            driver: .phoneNode(platform: .ios),
            probe: CameraFeatureRuntimeProbe(
                recordingState: .stopped,
                linkStatus: .connected(host: "192.168.8.176"),
                phoneLenses: proMaxLenses,
                phonePlatform: .ios
            )
        )
        let stopZoomFactors = profile.lensAndZoom.opticalStops.map(\.zoomFactor)
        let stopFocalLengths = profile.lensAndZoom.opticalStops.map(\.focalLengthEquivalentMm)
        #expect(stopZoomFactors == [0.5, 1.0, 5.0])
        #expect(stopFocalLengths == [13, 24, 120])

        // FOV fallback when nominalFocalLengthIn35mmFilm is unavailable (0 / nil).
        // 36 / (2 * tan(69.4 deg / 2)) ≈ 26.0mm; 36 / (2 * tan(28.0 deg / 2)) ≈ 72.2mm -> ~2.8x.
        let fovOnlyLenses = PhoneNodeOpticsCalculator.buildLensDescriptors(from: [
            PhoneNodeOpticsMeasurement(lens: .wide, nominalFocalLengthIn35mmFilm: nil, videoFieldOfViewDegrees: 69.4),
            PhoneNodeOpticsMeasurement(lens: .telephoto, nominalFocalLengthIn35mmFilm: nil, videoFieldOfViewDegrees: 28.0),
        ])
        #expect(fovOnlyLenses.count == 2)
        let wideMm = fovOnlyLenses[0].focalLengthEquivalentMm ?? 0
        let teleMm = fovOnlyLenses[1].focalLengthEquivalentMm ?? 0
        #expect((24...28).contains(wideMm))
        #expect((70...75).contains(teleMm))
        #expect(fovOnlyLenses[1].zoomFactor != 3.0)

        // Unknown hardware keeps focalLengthEquivalentMm strictly nil (never fabricated).
        let unknownLenses = PhoneNodeOpticsCalculator.buildLensDescriptors(from: [
            PhoneNodeOpticsMeasurement(lens: .wide, nominalFocalLengthIn35mmFilm: 0, videoFieldOfViewDegrees: 0),
        ])
        #expect(unknownLenses.first?.focalLengthEquivalentMm == nil)
    }

    @Test("Color space resolution, optics level filtering, and audio route snapshots reflect real hardware")
    func colorSpaceAndAudioRouteMetadata() {
        let log2 = PhoneNodeOpticsSnapshot.resolveColorDescriptors(captureColorSpaceName: "AppleLog2")
        #expect(log2.colorSpace == "AppleLog2")
        #expect(log2.primaries == "AppleWideGamut")
        #expect(log2.transfer == "AppleLog2")

        let hlg = PhoneNodeOpticsSnapshot.resolveColorDescriptors(captureColorSpaceName: "HLG_BT2020")
        #expect(hlg.primaries == "ITU_R_2020")
        #expect(hlg.transfer == "ITU_R_2100_HLG")

        let fullOptics = PhoneNodeOpticsSnapshot(
            lens: .telephoto,
            zoomFactor: 5.0,
            nominalFocalLengthIn35mmFilm: 120.0,
            videoFieldOfViewDegrees: 19.6,
            lensApertureFNumber: 2.8,
            startISO: 640,
            startExposureDurationSeconds: 1.0 / 60.0,
            startWhiteBalanceKelvin: 4800,
            startWhiteBalanceTint: 2.0,
            colorSpace: "AppleLog",
            colorPrimaries: "ITU_R_2020",
            transferFunction: "AppleLog",
            videoCodec: "hevc"
        )
        #expect(fullOptics.filtered(for: .off) == nil)
        let lensOnly = fullOptics.filtered(for: .lensAndColor)
        #expect(lensOnly?.nominalFocalLengthIn35mmFilm == 120.0)
        #expect(lensOnly?.colorSpace == "AppleLog")
        #expect(lensOnly?.startISO == nil)
        #expect(fullOptics.filtered(for: .full)?.startISO == 640)

        let usbAudio = PhoneNodeAudioRouteSnapshot(portType: "USBAudio", portName: "Scarlett 2i2", channelCount: 2, sampleRateHz: 48_000)
        #expect(usbAudio.isExternalInterface == true)
        #expect(usbAudio.channelDesignation == "USB-C Audio Interface")

        let ltcAudio = PhoneNodeAudioRouteSnapshot(portType: "LineIn", portName: "Tentacle Sync E", channelCount: 1, sampleRateHz: 48_000)
        #expect(ltcAudio.isExternalInterface == true)
        #expect(ltcAudio.channelDesignation == "LTC / Timecode Input")

        let builtIn = PhoneNodeAudioRouteSnapshot(portType: "MicrophoneBuiltIn", portName: "iPhone Microphone", channelCount: 1, sampleRateHz: 48_000)
        #expect(builtIn.isExternalInterface == false)
        #expect(builtIn.channelDesignation == "Built-In Microphone")
    }

    // MARK: 3. First-Frame `startPTS` Alignment, Clock Drift & Timecode Honesty

    @Test("PhoneNodeTimingRecord aligns first-frame UTC from startPTS latency, computes PPM drift, and enforces timecode uncertainty gate")
    func startPTSAlignmentClockDriftAndTimecodeHonesty() throws {
        // Callback arrived 125ms after first-frame startPTS; node clock is +20ms ahead of controller.
        let callbackWallUTC = Date(timeIntervalSince1970: 1_770_000_060.125)
        let startObs = try #require(PhoneClockObservation(
            phase: .start,
            offsetMs: 20.0,
            uncertaintyMs: 3.5,
            roundTripMs: 7,
            sampleCount: 4,
            observedAtControllerUTC: Date(timeIntervalSince1970: 1_770_000_060.0)
        ))
        var timing = PhoneNodeTimingRecord.alignFirstFrame(
            startPTSValue: 60_000,
            startPTSTimescale: 600,
            startPTSSeconds: 100.000,
            syncClockNowSeconds: 100.125,
            callbackWallUTC: callbackWallUTC,
            startClockObservation: startObs
        )
        #expect(abs((timing.callbackLatencyMs ?? 0) - 125.0) < 0.01)
        #expect(abs(timing.firstFrameNodeUTC.timeIntervalSince1970 - 1_770_000_060.000) < 0.001)
        #expect(abs((timing.firstFrameControllerUTC?.timeIntervalSince1970 ?? 0) - 1_770_000_059.980) < 0.001)

        // Record Stop observation 100 seconds later with +22.0 ms offset (+2.0 ms drift over 100s = +20 PPM).
        let stopObs = try #require(PhoneClockObservation(
            phase: .stop,
            offsetMs: 22.0,
            uncertaintyMs: 4.0,
            roundTripMs: 8,
            sampleCount: 8,
            observedAtControllerUTC: Date(timeIntervalSince1970: 1_770_000_160.0)
        ))
        timing.recordStop(atNodeUTC: callbackWallUTC.addingTimeInterval(100.0), stopClockObservation: stopObs)
        #expect(abs((timing.estimatedClockDriftPPM ?? 0) - 20.0) < 0.1)

        // Timecode generation requires BOTH controller `.generateWhenVerified` AND local consent.
        let broadcastPolicy = TakeMetadataPolicySnapshot.capture(
            from: ControllerPreferences(videoMetadata: .broadcast),
            at: callbackWallUTC
        )
        let allowed = PhoneNodeEffectiveMetadataPolicy.resolve(controllerPolicy: broadcastPolicy, localConsent: .default)
        let tcReq = try #require(timing.makeTimecodeStampRequest(fps: 29.97, policy: allowed))
        #expect(tcReq.source == .clockSynced)
        #expect(tcReq.rate == .fps2997DropFrame)
        #expect(tcReq.isEligibleForEmbeddedTrack == true)

        // Local opt-out blocks timecode stamping (fail-closed conjunction).
        var localNoTC = PhoneNodeLocalMetadataConsent.default
        localNoTC.allowClockSyncedTimecode = false
        let denied = PhoneNodeEffectiveMetadataPolicy.resolve(controllerPolicy: broadcastPolicy, localConsent: localNoTC)
        #expect(timing.makeTimecodeStampRequest(fps: 29.97, policy: denied) == nil)

        // High uncertainty (> 50ms) marks request ineligible for embedded tmcd (sidecar-only honesty).
        let highUncObs = try #require(PhoneClockObservation(
            phase: .start,
            offsetMs: 10.0,
            uncertaintyMs: 85.0,
            observedAtControllerUTC: callbackWallUTC
        ))
        let noisyTiming = PhoneNodeTimingRecord.alignFirstFrame(
            startPTSValue: 600,
            startPTSTimescale: 600,
            startPTSSeconds: 1.0,
            syncClockNowSeconds: 1.01,
            callbackWallUTC: callbackWallUTC,
            startClockObservation: highUncObs
        )
        let noisyReq = try #require(noisyTiming.makeTimecodeStampRequest(fps: 30.0, policy: allowed))
        #expect(noisyReq.isEligibleForEmbeddedTrack == false)
        #expect(noisyReq.sidecarOnlyReason != nil)

        // High-uncertainty timecode MUST NOT populate unqualified `Start TC:` in movie description inputs.
        let noisySidecar = PhoneNodeLocalSidecar(
            takeID: UUID(),
            clipFileName: "noisy.mov",
            deviceDisplayName: "iPhone",
            deviceModelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            resolution: .p4K,
            frameRate: 30.0,
            movieFragmentIntervalSeconds: 2.0,
            timing: noisyTiming
        )
        let noisyInputs = noisySidecar.makeStampingInputs(timecodeRequest: noisyReq)
        #expect(noisyInputs.camera.timecodeAtStart == nil)

        // Failed startPTS alignment (invalid startPTS or clock delta > 5s) MUST downgrade timecode
        // provenance to `.cameraEstimated` so unaligned callback wall time never authors a `tmcd` track.
        let unalignedTiming = PhoneNodeTimingRecord.alignFirstFrame(
            startPTSValue: nil,
            startPTSTimescale: nil,
            startPTSSeconds: nil,
            syncClockNowSeconds: 100.0,
            callbackWallUTC: callbackWallUTC,
            startClockObservation: startObs
        )
        #expect(unalignedTiming.hasVerifiedStartPTSAlignment == false)
        let unalignedReq = try #require(unalignedTiming.makeTimecodeStampRequest(fps: 30.0, policy: allowed))
        #expect(unalignedReq.source == .cameraEstimated)
        #expect(unalignedReq.isEligibleForEmbeddedTrack == false)

        // Mid-take periodic clock observation MUST NOT overwrite original startClockObservation,
        // and a late periodic observation when no start observation existed MUST NOT certify tmcd!
        let originalFirstFrameController = timing.firstFrameControllerUTC
        let reconnectObs = try #require(PhoneClockObservation(
            phase: .start,
            offsetMs: 500.0,
            uncertaintyMs: 1.0,
            observedAtControllerUTC: callbackWallUTC.addingTimeInterval(50)
        ))
        timing.applyClockObservation(reconnectObs)
        #expect(timing.startClockObservation?.offsetMs == 20.0)
        #expect(timing.firstFrameControllerUTC == originalFirstFrameController)

        var noStartClockTiming = PhoneNodeTimingRecord.alignFirstFrame(
            startPTSValue: 600,
            startPTSTimescale: 600,
            startPTSSeconds: 1.0,
            syncClockNowSeconds: 1.005,
            callbackWallUTC: callbackWallUTC,
            startClockObservation: nil
        )
        let latePeriodicObs = try #require(PhoneClockObservation(
            phase: .periodic,
            offsetMs: 15.0,
            uncertaintyMs: 2.0,
            observedAtControllerUTC: callbackWallUTC.addingTimeInterval(600)
        ))
        noStartClockTiming.applyClockObservation(latePeriodicObs)
        #expect(noStartClockTiming.startClockObservation == nil)
        #expect(noStartClockTiming.makeTimecodeStampRequest(fps: 30.0, policy: allowed) == nil)
    }

    // MARK: 4. Fail-Closed Privacy Conjunction & Pre-Roll `movieOutput.metadata`

    @Test("Pre-roll metadata enforces fail-closed privacy conjunction and never leaks UUID, MAC, IP, or unconsented GPS/venue")
    func preRollMetadataPrivacyInvariants() async {
        let rawUUID = UUID().uuidString
        #expect(PhoneNodeTakeContext.sanitizeSafeIdentifier(rawUUID) == nil)
        #expect(PhoneNodeTakeContext.sanitizeSafeIdentifier("192.168.8.176") == nil)
        #expect(PhoneNodeTakeContext.sanitizeSafeIdentifier("AA:BB:CC:DD:EE:FF") == nil)
        #expect(PhoneNodeTakeContext.sanitizeSafeIdentifier("CAM-A") == "CAM-A")

        var prefs = ControllerPreferences(showTitle: "Auditorium Night", locationTaggingEnabled: true)
        prefs.videoMetadata.scene = "Encore"
        prefs.videoMetadata.sensitive.venueName = true
        prefs.videoMetadata.sensitive.manualVenueLabel = "Carnegie Hall"
        prefs.videoMetadata.sensitive.embedGPSInVideo = true
        let controllerPolicy = TakeMetadataPolicySnapshot.capture(from: prefs, at: Date())

        let context = PhoneNodeTakeContext(
            showID: UUID(),
            showTitle: "Auditorium Night",
            takeNumber: 7,
            scene: "Encore",
            cameraAlias: rawUUID, // Hostile/accidental raw UUID MUST be stripped!
            cameraNickname: "Balcony iPhone",
            cameraRole: "Balcony Wide",
            metadataPolicy: controllerPolicy
        )
        #expect(context.cameraAlias == nil)

        #if canImport(AVFoundation)
        func loadStrings(_ items: [AVMetadataItem]) async -> [String] {
            var values: [String] = []
            for item in items {
                if let str = try? await item.load(.stringValue) {
                    values.append(str)
                }
            }
            return values
        }

        // Default local consent has `allowManualVenueLabel == false` and `allowGPSInVideo == false`.
        let itemsDefault = PhoneNodeQuickTimeMetadataBuilder.makePreRollMetadataItems(
            takeContext: context,
            localConsent: .default,
            deviceDisplayName: "Balcony iPhone",
            deviceModelName: "iPhone18,2",
            createdAtUTC: Date(timeIntervalSince1970: 1_770_000_000)
        )
        let hasLocation = itemsDefault.contains { LosslessVideoMetadataInjector.isLocationMetadataItem($0) }
        #expect(!hasLocation)

        let stringValues = await loadStrings(itemsDefault)
        let leakedUUID = stringValues.contains { $0.contains(rawUUID) }
        let leakedVenue = stringValues.contains { $0.contains("Carnegie Hall") }
        let hasTitle = stringValues.contains { $0.contains("Auditorium Night") && $0.contains("Take 7") }
        let hasScene = stringValues.contains { $0 == "Encore" }
        #expect(!leakedUUID)
        #expect(!leakedVenue)
        #expect(hasTitle)
        #expect(hasScene)

        // Enabling local `allowManualVenueLabel` allows the controller's manual venue label.
        var venueConsent = PhoneNodeLocalMetadataConsent.default
        venueConsent.allowManualVenueLabel = true
        let itemsWithVenue = PhoneNodeQuickTimeMetadataBuilder.makePreRollMetadataItems(
            takeContext: context,
            localConsent: venueConsent,
            deviceDisplayName: "Balcony iPhone",
            deviceModelName: "iPhone18,2",
            createdAtUTC: Date(timeIntervalSince1970: 1_770_000_000)
        )
        let venueStrings = await loadStrings(itemsWithVenue)
        let includesVenue = venueStrings.contains { $0.contains("Venue: Carnegie Hall") }
        #expect(includesVenue)

        // Disabling local `allowControllerIdentityMetadata` suppresses showTitle/take/scene/ProApps keys.
        var noIdentity = PhoneNodeLocalMetadataConsent.default
        noIdentity.allowControllerIdentityMetadata = false
        let itemsNoID = PhoneNodeQuickTimeMetadataBuilder.makePreRollMetadataItems(
            takeContext: context,
            localConsent: noIdentity,
            deviceDisplayName: "Balcony iPhone",
            deviceModelName: "iPhone18,2",
            createdAtUTC: Date(timeIntervalSince1970: 1_770_000_000)
        )
        let noIDStrings = await loadStrings(itemsNoID)
        let leakedShow = noIDStrings.contains { $0.contains("Auditorium Night") || $0.contains("Encore") }
        #expect(!leakedShow)

        // When Camera Name is disabled but Editor Tags/Alias is enabled and alias is missing,
        // `buildStudioMetadata` MUST NOT fall back to leaking the camera nickname / device name.
        var noCamNamePrefs = ControllerPreferences(showTitle: "Auditorium Night")
        noCamNamePrefs.videoMetadata.identity.cameraName = false
        noCamNamePrefs.videoMetadata.identity.editorTags = true
        let noCamNamePolicy = TakeMetadataPolicySnapshot.capture(from: noCamNamePrefs, at: Date())
        let noAliasContext = PhoneNodeTakeContext(
            showTitle: "Auditorium Night",
            cameraAlias: nil,
            cameraNickname: "Private Device Name",
            metadataPolicy: noCamNamePolicy
        )
        let studioNoCamName = PhoneNodeQuickTimeMetadataBuilder.buildStudioMetadata(
            takeContext: noAliasContext,
            localConsent: .default,
            deviceDisplayName: "Private Device Name"
        )
        #expect(studioNoCamName?.cameraName == nil)
        #expect(studioNoCamName?.cameraIdentifier == nil)
        #endif

        // Persisted local sidecar JSON MUST strip unconsented venue labels AND preserve fractional ms!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-sidecar-privacy-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fractionalDate = Date(timeIntervalSince1970: 1_770_000_000.980)
        let fractionalCueDate = Date(timeIntervalSince1970: 1_770_000_012.456)
        let movieURL = tempDir.appendingPathComponent("privacy_test.mov")
        let sidecar = PhoneNodeLocalSidecar(
            takeID: UUID(),
            clipFileName: movieURL.lastPathComponent,
            deviceDisplayName: "Balcony iPhone",
            deviceModelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            resolution: .p4K,
            frameRate: 30.0,
            movieFragmentIntervalSeconds: 2.0,
            takeContext: context,
            timing: PhoneNodeTimingRecord(firstFrameNodeUTC: fractionalDate),
            cues: [PhoneNodeCuePayload(cueType: .segment, label: "Song 1", timestampUTC: fractionalCueDate)],
            localConsent: .default
        )
        try? PhoneNodeLocalSidecarStore.save(sidecar, forMovieURL: movieURL)
        let sidecarFileURL = PhoneNodeLocalSidecarStore.sidecarURL(forMovieURL: movieURL)
        if let rawJSON = try? String(contentsOf: sidecarFileURL, encoding: .utf8) {
            #expect(!rawJSON.contains("Carnegie Hall"))
            #expect(!rawJSON.contains(rawUUID))
        } else {
            Issue.record("Expected local sidecar JSON to exist on disk")
        }
        if let reloaded = try? PhoneNodeLocalSidecarStore.load(forMovieURL: movieURL) {
            #expect(abs(reloaded.timing.firstFrameNodeUTC.timeIntervalSince1970 - 1_770_000_000.980) < 0.002)
            #expect(abs((reloaded.cues.first?.timestampUTC.timeIntervalSince1970 ?? 0) - 1_770_000_012.456) < 0.002)
        } else {
            Issue.record("Expected local sidecar JSON to reload cleanly")
        }
    }

    // MARK: 5. End-to-End Post-Stop Stamping & Crash-Recovery Retry (Uncompressed 32BGRA)

    #if canImport(AVFoundation) && canImport(CoreMedia) && canImport(CoreVideo)
    @Test("PhoneNodePostStopStamper stamps verified tmcd + chap onto isolated copy, preserves raw .mov, and recovers interrupted stamps after simulated crash")
    func postStopStampingAndCrashRecovery() async throws {
        let dir = try PhoneNodeTestMovieFactory.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawURL = dir.appendingPathComponent("StageCam_20261224_200000Z_AABBCCDD.mov")
        try await PhoneNodeTestMovieFactory.writeUncompressedBGRAMovie(to: rawURL, frameCount: 60, fps: 30)
        let rawBytesBefore = try Data(contentsOf: rawURL)

        let firstFrameUTC = Date(timeIntervalSince1970: 1_770_072_000.0) // 20:00:00Z exact
        let startObs = try #require(PhoneClockObservation(
            phase: .start,
            offsetMs: 0.0,
            uncertaintyMs: 3.0,
            roundTripMs: 6,
            sampleCount: 5,
            observedAtControllerUTC: firstFrameUTC
        ))
        var timing = PhoneNodeTimingRecord.alignFirstFrame(
            startPTSValue: 0,
            startPTSTimescale: 600,
            startPTSSeconds: 0.0,
            syncClockNowSeconds: 0.004,
            callbackWallUTC: firstFrameUTC.addingTimeInterval(0.004),
            startClockObservation: startObs
        )
        timing.recordStop(atNodeUTC: firstFrameUTC.addingTimeInterval(2.0))

        var prefs = ControllerPreferences(showTitle: "Spring Gala")
        prefs.videoMetadata = .broadcast
        prefs.videoMetadata.scene = "Act 1"
        let takePolicy = TakeMetadataPolicySnapshot.capture(from: prefs, at: firstFrameUTC)

        let context = PhoneNodeTakeContext(
            showID: UUID(),
            showTitle: "Spring Gala",
            takeNumber: 2,
            scene: "Act 1",
            cameraAlias: "CAM-A",
            cameraNickname: "Center iPhone",
            cameraRole: "Center",
            takeStartedAtUTC: firstFrameUTC,
            metadataPolicy: takePolicy,
            startClockObservation: startObs
        )

        let cue1 = PhoneNodeCuePayload(cueType: .segment, label: "Overture", timestampUTC: firstFrameUTC.addingTimeInterval(0.2))
        let cue2 = PhoneNodeCuePayload(cueType: .highlight, label: "Finale", timestampUTC: firstFrameUTC.addingTimeInterval(1.2))
        let badCue = PhoneNodeCuePayload(cueType: .badTake, label: "Skip Me", timestampUTC: firstFrameUTC.addingTimeInterval(1.6))

        let studio = PhoneNodeQuickTimeMetadataBuilder.buildStudioMetadata(
            takeContext: context,
            localConsent: .default,
            deviceDisplayName: "Center iPhone",
            originalFileName: rawURL.lastPathComponent
        )
        let sidecar = PhoneNodeLocalSidecar(
            takeID: UUID(),
            clipFileName: rawURL.lastPathComponent,
            deviceDisplayName: "Center iPhone",
            deviceModelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            resolution: .p4K,
            frameRate: 30.0,
            movieFragmentIntervalSeconds: 2.0,
            takeContext: context,
            timing: timing,
            optics: PhoneNodeOpticsSnapshot(lens: .wide, zoomFactor: 1.0, nominalFocalLengthIn35mmFilm: 24.0, colorSpace: "P3_D65"),
            audioRoute: PhoneNodeAudioRouteSnapshot(portType: "MicrophoneBuiltIn", portName: "iPhone Mic", channelCount: 1),
            cues: [cue1, cue2, badCue],
            localConsent: .default,
            studioMetadata: studio
        )
        try PhoneNodeLocalSidecarStore.save(sidecar, forMovieURL: rawURL)

        // 1. Enqueue while recording is active -> drain MUST pause without touching files.
        let pausedStamper = try PhoneNodePostStopStamper(
            recordingsDirectory: dir,
            isRecordingActive: { true },
            thermalStateProvider: { .nominal }
        )
        let enqueued = try #require(await pausedStamper.enqueuePostStopStamp(rawMovieURL: rawURL, sidecar: sidecar, clipDurationSeconds: 2.0))
        #expect(enqueued.chapters.map(\.title) == ["Overture", "Highlight: Finale"])
        let pausedOutcome = await pausedStamper.drainIfSafe()
        #expect(pausedOutcome == .pausedForRecording(remainingCount: 1))

        // 2. Simulate force-kill mid-stamp: mark entry `.inProgress` and leave orphaned staging file!
        let indexStore = PendingStampIndexStore(baseDirectory: dir)
        var simulatedCrashIndex = try indexStore.loadAndRecoverAfterCrash()
        simulatedCrashIndex.entries[0].status = .inProgress
        try indexStore.save(simulatedCrashIndex)
        let orphanURL = dir.appendingPathComponent(".stagecam-stamp-killed-midway.mov")
        try Data("partial".utf8).write(to: orphanURL)

        // 3. Simulate next app launch: fresh PhoneNodePostStopStamper recovers & cleans orphan!
        let recoveredStamper = try PhoneNodePostStopStamper(
            recordingsDirectory: dir,
            isRecordingActive: { false },
            thermalStateProvider: { .nominal }
        )
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))
        let pendingAfterRecovery = await recoveredStamper.pendingEntries()
        #expect(pendingAfterRecovery.count == 1)
        #expect(pendingAfterRecovery.first?.status == .pending)

        // 4. Drain cleanly on idle launch.
        let outcome = await recoveredStamper.drainIfSafe()
        #expect(outcome == .completed(stampedCount: 1, failedCount: 0))

        // Raw .mov MUST remain byte-for-byte untouched and playable!
        let rawBytesAfter = try Data(contentsOf: rawURL)
        #expect(rawBytesAfter == rawBytesBefore)

        // Isolated stamped .mov MUST exist with verified tmcd + chap + ProApps studio metadata + zero GPS.
        let stampedURL = dir.appendingPathComponent(PhoneNodePostStopStamper.stampedFileName(forRawFileName: rawURL.lastPathComponent))
        #expect(FileManager.default.fileExists(atPath: stampedURL.path))

        let stampedAsset = AVURLAsset(url: stampedURL)
        let tcTracks = try await stampedAsset.loadTracks(withMediaType: .timecode)
        #expect(tcTracks.count == 1)

        let chapterGroups = try await stampedAsset.loadChapterMetadataGroups(bestMatchingPreferredLanguages: ["en"])
        var chapterTitles: [String] = []
        for group in chapterGroups {
            if let first = group.items.first, let title = try? await first.load(.stringValue) {
                chapterTitles.append(title)
            }
        }
        #expect(chapterTitles == ["Overture", "Highlight: Finale"])

        let readStudio = await QuickTimeMovieStampingEngine.readStudioMetadata(from: stampedURL)
        #expect(readStudio.scene == "Act 1")
        #expect(readStudio.shot == "T002")
        #expect(readStudio.cameraIdentifier == "CAM-A")

        let metaItems = try await stampedAsset.load(.metadata)
        let hasGPS = metaItems.contains { LosslessVideoMetadataInjector.isLocationMetadataItem($0) }
        #expect(!hasGPS)
        var stampedStrings: [String] = []
        for item in metaItems {
            if let s = try? await item.load(.stringValue) {
                stampedStrings.append(s)
            }
        }
        let preservedOpticsInStampedMovie = stampedStrings.contains { $0.contains("Optics: 24mm P3_D65") }
        #expect(preservedOpticsInStampedMovie)

        // Companion local sidecar MUST reflect `.stamped` status, stamped filename, and actual tmcd outcome.
        let reloadedSidecar = try #require(try PhoneNodeLocalSidecarStore.load(forMovieURL: rawURL))
        #expect(reloadedSidecar.stampingStatus == .stamped)
        #expect(reloadedSidecar.stampedClipFileName == stampedURL.lastPathComponent)
        #expect(reloadedSidecar.timecodeOutcomeSummary?.contains("Authored tmcd") == true)

        // Crash between queue removal and sidecar update: resetting sidecar to `.pending` while
        // the valid stamped `.mov` already exists MUST repair the sidecar back to `.stamped` on launch!
        var crashedSidecar = reloadedSidecar
        crashedSidecar.stampingStatus = .pending
        crashedSidecar.stampedClipFileName = nil
        try PhoneNodeLocalSidecarStore.save(crashedSidecar, forMovieURL: rawURL)
        await recoveredStamper.recoverFinalizedPendingSidecars()
        let repairedSidecar = try #require(try PhoneNodeLocalSidecarStore.load(forMovieURL: rawURL))
        #expect(repairedSidecar.stampingStatus == .stamped)
        #expect(repairedSidecar.stampedClipFileName == stampedURL.lastPathComponent)
    }

    @Test("Post-stop stamper enforces identity opt-out in stamped .mov, recovers finalized sidecars missing from index, and pauses on thermal rise")
    func postStopStamperIdentityOptOutSidecarRecoveryAndThermalPause() async throws {
        let dir = try PhoneNodeTestMovieFactory.makeTempDir(prefix: "stagecam-phone-optout")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawURL = dir.appendingPathComponent("StageCam_20261224_210000Z_11223344.mov")
        try await PhoneNodeTestMovieFactory.writeUncompressedBGRAMovie(to: rawURL, frameCount: 30, fps: 30)

        let firstFrameUTC = Date(timeIntervalSince1970: 1_770_075_600.250)
        var timing = PhoneNodeTimingRecord.alignFirstFrame(
            startPTSValue: 0,
            startPTSTimescale: 600,
            startPTSSeconds: 0.0,
            syncClockNowSeconds: 0.005,
            callbackWallUTC: firstFrameUTC.addingTimeInterval(0.005),
            startClockObservation: nil
        )
        timing.recordStop(atNodeUTC: firstFrameUTC.addingTimeInterval(1.0))

        var noIdentityConsent = PhoneNodeLocalMetadataConsent.default
        noIdentityConsent.allowControllerIdentityMetadata = false

        let context = PhoneNodeTakeContext(
            showID: UUID(),
            showTitle: "Private Rehearsal",
            takeNumber: 9,
            scene: "Secret Act",
            cameraAlias: "CAM-Z",
            cameraNickname: "Private iPhone",
            cameraRole: "Stage Right"
        )
        let studio = PhoneNodeQuickTimeMetadataBuilder.buildStudioMetadata(
            takeContext: context,
            localConsent: noIdentityConsent,
            deviceDisplayName: "Private iPhone",
            originalFileName: rawURL.lastPathComponent
        )
        #expect(studio == nil)

        // Save finalized `.pending` sidecar WITHOUT writing `pending-stamps.json` (simulates iOS
        // killing the app in the gap between sidecar write and async enqueue).
        let sidecar = PhoneNodeLocalSidecar(
            takeID: UUID(),
            clipFileName: rawURL.lastPathComponent,
            stampingStatus: .pending,
            deviceDisplayName: "Private iPhone",
            deviceModelName: "iPhone18,2",
            osVersion: "iOS 26.0",
            resolution: .p4K,
            frameRate: 30.0,
            movieFragmentIntervalSeconds: 2.0,
            takeContext: context,
            timing: timing,
            localConsent: noIdentityConsent,
            studioMetadata: studio
        )
        try PhoneNodeLocalSidecarStore.save(sidecar, forMovieURL: rawURL)

        // 1. Fresh stamper with `.serious` thermal state recovers the orphaned finalized sidecar
        //    into `pending-stamps.json` and pauses cleanly without stamping!
        let hotStamper = try PhoneNodePostStopStamper(
            recordingsDirectory: dir,
            isRecordingActive: { false },
            thermalStateProvider: { .serious }
        )
        let hotOutcome = await hotStamper.drainIfSafe()
        #expect(hotOutcome == .pausedForThermal(thermalState: .serious, remainingCount: 1))

        // 2. After cooling to `.nominal`, stamper finishes stamping and stamped `.mov` MUST have
        //    ZERO ProApps studio keys and ZERO leaked show/scene/alias strings!
        let coolStamper = try PhoneNodePostStopStamper(
            recordingsDirectory: dir,
            isRecordingActive: { false },
            thermalStateProvider: { .nominal }
        )
        let coolOutcome = await coolStamper.drainIfSafe()
        #expect(coolOutcome == .completed(stampedCount: 1, failedCount: 0))

        let stampedURL = dir.appendingPathComponent(PhoneNodePostStopStamper.stampedFileName(forRawFileName: rawURL.lastPathComponent))
        let readStudio = await QuickTimeMovieStampingEngine.readStudioMetadata(from: stampedURL)
        #expect(readStudio.reel == nil)
        #expect(readStudio.scene == nil)
        #expect(readStudio.shot == nil)
        #expect(readStudio.angle == nil)
        #expect(readStudio.cameraName == nil)
        #expect(readStudio.cameraIdentifier == nil)

        let stampedAsset = AVURLAsset(url: stampedURL)
        let metaItems = try await stampedAsset.load(.metadata)
        var allStrings: [String] = []
        for item in metaItems {
            if let str = try? await item.load(.stringValue) {
                allStrings.append(str)
            }
        }
        let leakedPrivate = allStrings.contains {
            $0.contains("Private Rehearsal") || $0.contains("Secret Act") || $0.contains("CAM-Z")
        }
        #expect(!leakedPrivate)
    }
    #endif

    // MARK: 6. StageControllerStore Take Context & Live Cue Relay Hook

    @Test("StageControllerStore relays take context and idempotent live cues to connected metadata-capable PhoneCameraSession")
    @MainActor
    func stageControllerStoreRelaysTakeContextAndLiveCues() async throws {
        let backend = MetadataLoopbackBackend()
        let fabric = MetaLoopbackFabric()
        let server = PhoneCameraServer(transport: fabric, backend: backend, telemetryInterval: .seconds(60))
        #expect(server.start(preferredPort: 47893))
        defer { server.stop() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stagecam-store-phone-meta-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cam = KitCamera(
            nickname: "Booth iPhone",
            role: "Booth",
            family: .iPhoneCamera,
            modelName: "iPhone18,2",
            lastKnownHost: "192.168.8.176",
            lastKnownPort: 47893,
            capabilities: [
                .joinShowNetwork: .confirmed,
                .startStopRecording: .confirmed,
                .recordingState: .confirmed,
            ]
        )
        var kit = ShowKit(
            showNetworkSSID: "SHOW_5G",
            cameras: [cam],
            preferences: ControllerPreferences(showTitle: "Evening Concert")
        )
        kit.preferences.videoMetadata.scene = "Set 1"

        let store = StageControllerStore(
            transport: MetaTestNoopDJITransport(),
            phoneTransport: fabric,
            persistence: InMemoryShowKitStore(initial: kit),
            secrets: InMemorySecretStore(),
            takeSidecars: InMemoryShowTakeSidecarStore(),
            locationProvider: NullLocationTaggingProvider(),
            phoneTiming: PhoneCameraSession.TimingPolicy(keepaliveInterval: .zero)
        )

        let phoneSession = try #require(store.phoneSessions[cam.id])
        defer { phoneSession.disconnect() }
        await phoneSession.connect()
        #expect(phoneSession.linkStatus.isConnected)

        let startResult = await store.startAllEligible()
        #expect(startResult?.confirmedCameraIDs == [cam.id])

        // Wait for take context sync after beginOrExtendTakeSidecar assigns showID, takeNumber, cameraAlias.
        let syncedContext = await waitFor {
            backend.syncedTakeContexts.last?.takeNumber == 1
                && backend.syncedTakeContexts.last?.showTitle == "Evening Concert"
        }
        #expect(syncedContext)
        #expect(backend.syncedTakeContexts.last?.scene == "Set 1")
        #expect(backend.syncedTakeContexts.last?.cameraAlias == "CAM-A")

        // Dropping a live cue on the controller MUST relay to the rolling iPhone node.
        let marker = try #require(store.addCueMarker(type: .segment, label: "Song One"))
        let gotLiveCue = await waitFor { backend.cueJournal.orderedCues.contains(where: { $0.id == marker.id }) }
        #expect(gotLiveCue)
        #expect(backend.cueJournal.orderedCues.first?.label == "Song One")

        phoneSession.disconnect()
    }
}
