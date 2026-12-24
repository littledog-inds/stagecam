import Foundation
import OpenCineCore
import Testing
@testable import StageCamKit

// MARK: - Simulated Android Camera2 Node Wire Harness

/// Minimal fake TCP peer that speaks raw framed JSON + binary preview bytes exactly as the
/// Kotlin Android companion (`AndroidCompanion`) writes them on the wire.
@MainActor
private final class RawAndroidNodeHandle: PhoneCameraConnectionHandle {
    let resolvedHost: String
    let resolvedPort: UInt16
    var isClosed = false
    var receivedCommands: [PhoneCameraCommand] = []

    private let onCommand: @MainActor (PhoneCameraCommand, RawAndroidNodeHandle) -> Void
    private let onDeliverToSession: @MainActor (Data) -> Void
    private let onDisconnect: @MainActor (String?) -> Void
    private var inboundDecoder = PhoneCameraFrameDecoder()

    init(
        host: String,
        port: UInt16,
        onCommand: @escaping @MainActor (PhoneCameraCommand, RawAndroidNodeHandle) -> Void,
        onDeliverToSession: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) {
        self.resolvedHost = host
        self.resolvedPort = port
        self.onCommand = onCommand
        self.onDeliverToSession = onDeliverToSession
        self.onDisconnect = onDisconnect
    }

    func send(_ data: Data) async throws {
        guard !isClosed else { throw PhoneCameraTransportError.connectionClosed }
        let frames = try inboundDecoder.append(data)
        for frame in frames {
            guard case .controlJSON(let payload) = frame else { continue }
            let cmd = try PhoneCameraFrameCodec.decodeCommand(payload)
            receivedCommands.append(cmd)
            onCommand(cmd, self)
        }
    }

    func deliverRawJSON(_ json: String) throws {
        guard !isClosed else { return }
        let frame = try PhoneCameraFrameCodec.encodeFrame(kind: .controlJSON, payload: Data(json.utf8))
        Task { @MainActor in
            guard !self.isClosed else { return }
            self.onDeliverToSession(frame)
        }
    }

    func deliverRawFramedBytes(_ framedBytes: Data) {
        guard !isClosed else { return }
        Task { @MainActor in
            guard !self.isClosed else { return }
            self.onDeliverToSession(framedBytes)
        }
    }

    func simulateDrop(reason: String = "Wi-Fi drop") {
        guard !isClosed else { return }
        isClosed = true
        onDisconnect(reason)
    }

    func close() {
        isClosed = true
    }
}

@MainActor
private final class SimulatedAndroidNodeTransport: PhoneCameraTransport {
    let nodeID = UUID(uuidString: "7F3C2E10-9B41-4A12-9C7A-1234567890AB")!
    var isRecording = false
    var activeTakeID: UUID?
    var activeLensRaw = "wide"
    var clockSkewMs: Int64 = 42
    var nodeProcessingMs: Int64 = 2
    var onPingBeforePong: (() -> Void)?
    var isPreviewStreaming = false
    var stopCommandsReceived = 0
    var activeHandle: RawAndroidNodeHandle?

    func browseBonjour() -> AsyncStream<PhoneCameraDiscoveryEvent> {
        let node = PhoneCameraDiscoveredNode(
            serviceName: "Galaxy S25 Ultra",
            displayName: "Galaxy S25 Ultra",
            nodeID: nodeID,
            host: "192.168.8.154",
            port: PhoneCameraProtocol.defaultPort,
            modelName: "Samsung SM-S938U",
            platform: .android
        )
        return AsyncStream { continuation in
            continuation.yield(.discovered(node))
            continuation.finish()
        }
    }

    func stopBonjourBrowse() {}

    func connect(
        host: String,
        port: UInt16,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        let handle = RawAndroidNodeHandle(
            host: host,
            port: port,
            onCommand: { [weak self] command, peer in
                self?.handleAndroidCommand(command, on: peer)
            },
            onDeliverToSession: onData,
            onDisconnect: onDisconnect
        )
        activeHandle = handle
        return handle
    }

    func connect(
        bonjourServiceName: String,
        onData: @escaping @MainActor (Data) -> Void,
        onDisconnect: @escaping @MainActor (String?) -> Void
    ) async throws -> any PhoneCameraConnectionHandle {
        try await connect(
            host: "192.168.8.154",
            port: PhoneCameraProtocol.defaultPort,
            onData: onData,
            onDisconnect: onDisconnect
        )
    }

    func statusJSON() -> String {
        let elapsedField = isRecording ? "\"recordingElapsedSeconds\":18," : ""
        let takeField = activeTakeID.map { "\"activeTakeID\":\"\($0.uuidString)\"," } ?? ""
        return """
        {
          "nodeID":"\(nodeID.uuidString)",
          "deviceName":"Galaxy S25 Ultra",
          "modelName":"Samsung SM-S938U",
          "osVersion":"Android 15 (API 35)",
          "isRecording":\(isRecording ? "true" : "false"),
          \(elapsedField)
          \(takeField)
          "activeLens":"\(activeLensRaw)",
          "availableLenses":[
            {"lens":"ultraWide","displayLabel":"0.6x","zoomFactor":0.6,"physicalCameraID":"2","focalLengthEquivalentMm":13},
            {"lens":"wide","displayLabel":"1x","zoomFactor":1.0,"physicalCameraID":"0","focalLengthEquivalentMm":24},
            {"lens":"telephoto","displayLabel":"3x","zoomFactor":3.0,"physicalCameraID":"5","focalLengthEquivalentMm":67},
            {"lens":"superTelephoto","displayLabel":"5x","zoomFactor":5.0,"physicalCameraID":"6","focalLengthEquivalentMm":111}
          ],
          "resolution":"4K",
          "frameRate":30.0,
          "movieFragmentIntervalSeconds":2.0,
          "batteryPercent":92,
          "isCharging":true,
          "storageFreeMB":210000,
          "storageTotalMB":512000,
          "recordRemainingSeconds":18000,
          "thermalState":"nominal",
          "audioLeftDBFS":-20.5,
          "audioRightDBFS":-19.8,
          "isPreviewStreaming":\(isPreviewStreaming ? "true" : "false"),
          "serverPort":47812,
          "platform":"android",
          "containerFormat":"mp4-segmented",
          "videoCodec":"hevc"
        }
        """
    }

    private func handleAndroidCommand(_ command: PhoneCameraCommand, on peer: RawAndroidNodeHandle) {
        switch command {
        case let .probeIdentity(requestID):
            let identity = """
            {"type":"identity","requestID":"\(requestID.uuidString)","nodeID":"\(nodeID.uuidString)","deviceName":"Android Test Node","protocolVersion":1}
            """
            try? peer.deliverRawJSON(identity)

        case .hello:
            let welcome = """
            {"type":"welcome","protocolVersion":1,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(welcome)

        case let .identifyStatus(requestID):
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"identifyStatus","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .selectLens(requestID, lens):
            if isRecording {
                let reply = """
                {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"selectLens","accepted":false,"errorCode":"recording_active","message":"Stop recording before switching lenses.","status":\(statusJSON())}
                """
                try? peer.deliverRawJSON(reply)
                return
            }
            activeLensRaw = lens.rawValue
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"selectLens","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .startRecording(requestID, requireStopped, _):
            if isRecording && requireStopped {
                let reply = """
                {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"startRecording","accepted":false,"errorCode":"already_recording","message":"Already recording.","status":\(statusJSON())}
                """
                try? peer.deliverRawJSON(reply)
                return
            }
            if !isRecording {
                isRecording = true
                activeTakeID = UUID(uuidString: "A0B1C2D3-E4F5-4A6B-8C9D-0E1F2A3B4C5D")!
            }
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"startRecording","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .stopRecording(requestID, expectedTakeID, _):
            stopCommandsReceived += 1
            if isRecording, let expectedTakeID, expectedTakeID != activeTakeID {
                let reply = """
                {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"stopRecording","accepted":false,"errorCode":"take_mismatch","message":"Active take changed.","status":\(statusJSON())}
                """
                try? peer.deliverRawJSON(reply)
                return
            }
            isRecording = false
            activeTakeID = nil
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"stopRecording","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .startPreview(requestID, _, _, _):
            isPreviewStreaming = true
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"startPreview","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .stopPreview(requestID):
            isPreviewStreaming = false
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"stopPreview","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .ping(timestampMs):
            // Simulate symmetric 4 ms network half-RTT (2 ms each way) + node skew + processing.
            let t2 = timestampMs + 2 + clockSkewMs
            let t3 = t2 + nodeProcessingMs
            onPingBeforePong?()
            let pong = """
            {"type":"pong","timestampMs":\(timestampMs),"nodeReceiveTimestampMs":\(t2),"nodeTransmitTimestampMs":\(t3)}
            """
            try? peer.deliverRawJSON(pong)

        case let .setFormat(requestID, _, _):
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"setFormat","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .syncTakeContext(requestID, _, _, _):
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"syncTakeContext","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .recordCue(requestID, _, _):
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"recordCue","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)

        case let .clockSync(requestID, _, _):
            let reply = """
            {"type":"commandReply","requestID":"\(requestID.uuidString)","command":"clockSync","accepted":true,"status":\(statusJSON())}
            """
            try? peer.deliverRawJSON(reply)
        }
    }
}

// MARK: - Wire Compatibility Tests

@Suite("Issue #31 Android Companion Wire Compatibility & Clock Sync", .serialized)
struct AndroidCompanionProtocolTests {

    @Test("Decodes Samsung Galaxy Ultra 4-lens and Pixel Pro 3-lens Android JSON status payloads")
    func decodesSamsungAndPixelMultiLensPayloads() throws {
        let samsungWelcome = """
        {
          "type": "welcome",
          "protocolVersion": 1,
          "status": {
            "nodeID": "7F3C2E10-9B41-4A12-9C7A-1234567890AB",
            "deviceName": "Galaxy S25 Ultra",
            "modelName": "Samsung SM-S938U",
            "osVersion": "Android 15 (API 35)",
            "isRecording": true,
            "recordingElapsedSeconds": 47,
            "activeTakeID": "11111111-2222-4333-8444-555555555555",
            "activeLens": "superTelephoto",
            "availableLenses": [
              {"lens": "ultraWide", "displayLabel": "0.6x", "zoomFactor": 0.6, "physicalCameraID": "2", "focalLengthEquivalentMm": 13},
              {"lens": "wide", "displayLabel": "1x", "zoomFactor": 1.0, "physicalCameraID": "0", "focalLengthEquivalentMm": 24},
              {"lens": "telephoto", "displayLabel": "3x", "zoomFactor": 3.0, "physicalCameraID": "5", "focalLengthEquivalentMm": 67},
              {"lens": "superTelephoto", "displayLabel": "5x", "zoomFactor": 5.0, "physicalCameraID": "6", "focalLengthEquivalentMm": 111}
            ],
            "resolution": "4K",
            "frameRate": 30.0,
            "movieFragmentIntervalSeconds": 2.0,
            "batteryPercent": 88,
            "isCharging": true,
            "storageFreeMB": 195000,
            "storageTotalMB": 512000,
            "recordRemainingSeconds": 14400,
            "thermalState": "nominal",
            "isPreviewStreaming": false,
            "serverPort": 47812,
            "platform": "android",
            "clockOffsetMs": 12.5,
            "clockUncertaintyMs": 1.5,
            "containerFormat": "mp4-segmented",
            "videoCodec": "hevc"
          }
        }
        """

        let event = try PhoneCameraFrameCodec.decodeEvent(Data(samsungWelcome.utf8))
        guard case let .welcome(version, status) = event else {
            Issue.record("Expected .welcome event")
            return
        }
        #expect(version == 1)
        #expect(status.platform == .android)
        #expect(status.containerFormat == "mp4-segmented")
        #expect(status.videoCodec == "hevc")
        #expect(status.movieFragmentIntervalSeconds == 2.0)
        #expect(status.isRecording == true)
        #expect(status.recordingElapsedSeconds == 47)
        #expect(status.activeTakeID == UUID(uuidString: "11111111-2222-4333-8444-555555555555"))
        #expect(status.activeLens == .superTelephoto)
        #expect(status.availableLenses.map(\.lens) == [.ultraWide, .wide, .telephoto, .superTelephoto])
        #expect(status.availableLenses.map(\.displayLabel) == ["0.6x", "1x", "3x", "5x"])
        #expect(status.availableLenses[3].physicalCameraID == "6")
        #expect(status.availableLenses[3].focalLengthEquivalentMm == 111)
        #expect(status.clockOffsetMs == 12.5)
        #expect(status.clockUncertaintyMs == 1.5)

        // Google Pixel 9 Pro exposes 0.5x Ultra Wide, 1x Wide, and 5x Super Telephoto (no 3x).
        let pixelStatus = """
        {
          "type": "status",
          "status": {
            "nodeID": "9A8B7C6D-5E4F-4A3B-9C2D-1E0F9A8B7C6D",
            "deviceName": "Pixel 9 Pro",
            "modelName": "Google Pixel 9 Pro",
            "osVersion": "Android 15 (API 35)",
            "isRecording": false,
            "activeLens": "wide",
            "availableLenses": [
              {"lens": "ultraWide", "displayLabel": "0.5x", "zoomFactor": 0.5, "physicalCameraID": "2", "focalLengthEquivalentMm": 12},
              {"lens": "wide", "displayLabel": "1x", "zoomFactor": 1.0, "physicalCameraID": "0", "focalLengthEquivalentMm": 24},
              {"lens": "superTelephoto", "displayLabel": "5x", "zoomFactor": 5.0, "physicalCameraID": "3", "focalLengthEquivalentMm": 115}
            ],
            "resolution": "4K",
            "frameRate": 30.0,
            "movieFragmentIntervalSeconds": 2.0,
            "thermalState": "fair",
            "isPreviewStreaming": false,
            "serverPort": 47812,
            "platform": "android",
            "containerFormat": "fmp4",
            "videoCodec": "h264"
          }
        }
        """

        let pixelEvent = try PhoneCameraFrameCodec.decodeEvent(Data(pixelStatus.utf8))
        guard case let .status(pStatus) = pixelEvent else {
            Issue.record("Expected .status event")
            return
        }
        #expect(pStatus.platform == .android)
        #expect(pStatus.availableLenses.map(\.lens) == [.ultraWide, .wide, .superTelephoto])
        #expect(pStatus.availableLenses.map(\.displayLabel) == ["0.5x", "1x", "5x"])
        #expect(pStatus.containerFormat == "fmp4")
        #expect(pStatus.videoCodec == "h264")
    }

    @Test("Backward-compatible decoding for legacy v1 iOS payloads, unknown platforms, and legacy/extended pongs")
    func backwardCompatibleWireDecoding() throws {
        // Legacy iOS status payload omits platform, clockOffsetMs, containerFormat, videoCodec, physicalCameraID.
        let legacyStatusJSON = """
        {
          "type": "status",
          "status": {
            "nodeID": "22222222-3333-4444-8555-666666666666",
            "deviceName": "Stage iPhone",
            "modelName": "iPhone18,2",
            "osVersion": "iOS 26.0",
            "isRecording": false,
            "activeLens": "wide",
            "availableLenses": [
              {"lens": "wide", "displayLabel": "1x", "zoomFactor": 1.0}
            ],
            "resolution": "4K",
            "frameRate": 30.0,
            "movieFragmentIntervalSeconds": 2.0,
            "thermalState": "nominal",
            "isPreviewStreaming": false,
            "serverPort": 47812
          }
        }
        """
        let legacyEvent = try PhoneCameraFrameCodec.decodeEvent(Data(legacyStatusJSON.utf8))
        guard case let .status(legacy) = legacyEvent else {
            Issue.record("Expected .status")
            return
        }
        #expect(legacy.platform == nil)
        #expect(legacy.containerFormat == nil)
        #expect(legacy.videoCodec == nil)
        #expect(legacy.availableLenses.first?.physicalCameraID == nil)

        // Unknown future platform string must degrade safely to .unknown instead of throwing.
        let futurePlatformJSON = legacyStatusJSON.replacingOccurrences(
            of: "\"serverPort\": 47812",
            with: "\"serverPort\": 47812, \"platform\": \"harmonyos\""
        )
        let futureEvent = try PhoneCameraFrameCodec.decodeEvent(Data(futurePlatformJSON.utf8))
        guard case let .status(futureStatus) = futureEvent else {
            Issue.record("Expected .status")
            return
        }
        #expect(futureStatus.platform == .unknown)

        // Legacy pong without node timestamps decodes with nil t2/t3.
        let legacyPong = try PhoneCameraFrameCodec.decodeEvent(
            Data("{\"type\":\"pong\",\"timestampMs\":1766422200000}".utf8)
        )
        #expect(legacyPong == .pong(timestampMs: 1_766_422_200_000, nodeReceiveTimestampMs: nil, nodeTransmitTimestampMs: nil))

        // Android clock-sync pong with t2/t3 decodes exact timestamps.
        let syncPong = try PhoneCameraFrameCodec.decodeEvent(
            Data("{\"type\":\"pong\",\"timestampMs\":1766422200000,\"nodeReceiveTimestampMs\":1766422200044,\"nodeTransmitTimestampMs\":1766422200046}".utf8)
        )
        #expect(syncPong == .pong(
            timestampMs: 1_766_422_200_000,
            nodeReceiveTimestampMs: 1_766_422_200_044,
            nodeTransmitTimestampMs: 1_766_422_200_046
        ))
    }

    @Test("NTP / RecSync 4-timestamp clock estimator selects minimum-RTT sample and rejects invalid timestamps")
    func clockSyncEstimatorMinimumRttFilter() {
        var estimator = PhoneClockSyncEstimator(maxSamples: 4)

        // Sample 1: noisy 30 ms asymmetric Wi-Fi spike (offset biased by +10 ms).
        let e1 = estimator.recordExchange(
            t1ControllerSendMs: 10_000,
            t2NodeReceiveMs: 10_075, // +50 skew + 25 ms uplink delay
            t3NodeTransmitMs: 10_077, // 2 ms node processing
            t4ControllerReceiveMs: 10_032 // 5 ms downlink delay => RTT = 30 ms
        )
        #expect(e1?.roundTripMs == 30)
        #expect(e1?.offsetMs == 60.0)

        // Sample 2: clean 4 ms symmetric LAN exchange with true +50 ms node skew.
        let e2 = estimator.recordExchange(
            t1ControllerSendMs: 11_000,
            t2NodeReceiveMs: 11_052, // +50 skew + 2 ms uplink
            t3NodeTransmitMs: 11_054, // 2 ms node processing
            t4ControllerReceiveMs: 11_006 // 2 ms downlink => RTT = 4 ms
        )
        #expect(e2?.roundTripMs == 4)
        #expect(e2?.offsetMs == 50.0)
        #expect(e2?.uncertaintyMs == 2.0)
        #expect(e2?.sampleCount == 2)

        // Sample 3: another jitter spike MUST NOT displace the 4 ms best sample.
        let e3 = estimator.recordExchange(
            t1ControllerSendMs: 12_000,
            t2NodeReceiveMs: 12_090,
            t3NodeTransmitMs: 12_092,
            t4ControllerReceiveMs: 12_046
        )
        #expect(e3?.roundTripMs == 4)
        #expect(e3?.offsetMs == 50.0)

        // Invalid backward clock jump (t4 < t1 or t3 < t2) returns nil and leaves estimate untouched.
        #expect(estimator.recordExchange(
            t1ControllerSendMs: 13_000,
            t2NodeReceiveMs: 13_050,
            t3NodeTransmitMs: 13_051,
            t4ControllerReceiveMs: 12_999
        ) == nil)
        #expect(estimator.recordExchange(
            t1ControllerSendMs: 13_000,
            t2NodeReceiveMs: 13_055,
            t3NodeTransmitMs: 13_050,
            t4ControllerReceiveMs: 13_010
        ) == nil)
        // Hostile / extreme Int64 boundaries must return nil rather than trap on signed overflow.
        #expect(estimator.recordExchange(
            t1ControllerSendMs: 1_766_422_200_000,
            t2NodeReceiveMs: Int64.min,
            t3NodeTransmitMs: 0,
            t4ControllerReceiveMs: 1_766_422_200_010
        ) == nil)
        #expect(estimator.recordExchange(
            t1ControllerSendMs: Int64.min,
            t2NodeReceiveMs: 0,
            t3NodeTransmitMs: 1,
            t4ControllerReceiveMs: Int64.max
        ) == nil)
        #expect(estimator.currentEstimate?.offsetMs == 50.0)
        #expect(estimator.currentEstimate?.sampleCount == 3)
    }

    @Test("PhoneCameraSession interoperates end-to-end with raw Android node bytes (lenses, clock sync, disconnect safety, preview)")
    @MainActor
    func sessionInteroperatesWithAndroidNodeWireStream() async throws {
        let transport = SimulatedAndroidNodeTransport()
        let cam = KitCamera(
            nickname: "Galaxy Stage Left",
            role: "Tele",
            family: .iPhoneCamera,
            modelName: "Samsung SM-S938U",
            lastKnownHost: "192.168.8.154",
            lastKnownPort: PhoneCameraProtocol.defaultPort
        )

        // Deterministic wall clock that advances +6 ms between sendClockSyncPing (t1) and pong receipt (t4):
        // totalElapsed = 6 ms, nodeProcessing = 2 ms => RTT = 4 ms, skew = +42 ms.
        final class StepClock: @unchecked Sendable {
            private let lock = NSLock()
            private var currentMs: Int64 = 1_766_422_200_000
            func readDate() -> Date {
                lock.withLock { Date(timeIntervalSince1970: Double(currentMs) / 1000.0) }
            }
            func advance(ms: Int64) {
                lock.withLock { currentMs += ms }
            }
        }
        let clock = StepClock()
        transport.onPingBeforePong = { clock.advance(ms: 6) }

        let session = PhoneCameraSession(
            camera: cam,
            transport: transport,
            timing: .init(commandTimeout: .seconds(1), keepaliveInterval: .zero, reconnectDelays: []),
            dateNow: { clock.readDate() }
        )

        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.nodePlatform == .android)
        #expect(session.containerFormat == "mp4-segmented")
        #expect(session.videoCodec == "hevc")
        #expect(session.movieFragmentIntervalSeconds == 2.0)
        #expect(session.availableLenses.map(\.lens) == [.ultraWide, .wide, .telephoto, .superTelephoto])
        #expect(session.camera.capabilities[.switchLensOrZoom] == .confirmed)
        #expect(session.telemetry.recording == .stopped)

        // 1. Switch to 5x Super Telephoto on Samsung Galaxy Ultra.
        let switched = await session.selectLens(.superTelephoto)
        #expect(switched == true)
        #expect(session.activeLens == .superTelephoto)
        #expect(transport.activeLensRaw == "superTelephoto")

        // 2. Extreme node-reported clockUncertaintyMs clamps safely when clockSyncEstimate is still nil,
        // and is then cleanly superseded by a real 4-timestamp ping/pong exchange.
        let extremeStatus = """
        {"type":"status","status":{"nodeID":"\(transport.nodeID.uuidString)","deviceName":"Galaxy S25 Ultra","modelName":"Samsung SM-S938U","osVersion":"Android 15 (API 35)","isRecording":false,"activeLens":"superTelephoto","availableLenses":[{"lens":"ultraWide","displayLabel":"0.6x","zoomFactor":0.6,"physicalCameraID":"2","focalLengthEquivalentMm":13},{"lens":"wide","displayLabel":"1x","zoomFactor":1.0,"physicalCameraID":"0","focalLengthEquivalentMm":24},{"lens":"telephoto","displayLabel":"3x","zoomFactor":3.0,"physicalCameraID":"5","focalLengthEquivalentMm":67},{"lens":"superTelephoto","displayLabel":"5x","zoomFactor":5.0,"physicalCameraID":"6","focalLengthEquivalentMm":111}],"resolution":"4K","frameRate":30.0,"movieFragmentIntervalSeconds":2.0,"thermalState":"nominal","isPreviewStreaming":false,"serverPort":47812,"platform":"android","clockOffsetMs":15.0,"clockUncertaintyMs":1e20}}
        """
        try transport.activeHandle?.deliverRawJSON(extremeStatus)
        for _ in 0..<25 where session.clockSyncEstimate == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.clockSyncEstimate?.uncertaintyMs == 60_000.0)
        #expect(session.clockSyncEstimate?.roundTripMs == 120_000)

        // Clock sync ping/pong computes exact +42 ms offset and 2.0 ms uncertainty deterministically.
        await session.sendClockSyncPing()
        for _ in 0..<25 where session.clockSyncEstimate?.offsetMs != 42.0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.clockSyncEstimate?.offsetMs == 42.0)
        #expect(session.clockSyncEstimate?.roundTripMs == 4)
        #expect(session.clockSyncEstimate?.uncertaintyMs == 2.0)

        // Unsolicited / unmatched pong MUST NOT corrupt the established clock offset.
        try transport.activeHandle?.deliverRawJSON(
            "{\"type\":\"pong\",\"timestampMs\":999999,\"nodeReceiveTimestampMs\":1005000,\"nodeTransmitTimestampMs\":1005001}"
        )
        try? await Task.sleep(for: .milliseconds(25))
        #expect(session.clockSyncEstimate?.offsetMs == 42.0)

        // 3. Start recording and confirm takeID + fragmented MP4 telemetry.
        let startOutcome = await session.startRecording()
        #expect(startOutcome == .confirmed)
        #expect(transport.isRecording == true)
        let takeID = session.activeTakeID
        #expect(takeID == UUID(uuidString: "A0B1C2D3-E4F5-4A6B-8C9D-0E1F2A3B4C5D"))

        // Lens change while recording is rejected without affecting recording.
        #expect(await session.selectLens(.ultraWide) == false)
        #expect(transport.isRecording == true)

        // 4. Binary preview frame matching the exact hex vector in docs/protocols/stagecam-camera-node.md.
        session.setInlinePreviewEnabled(true)
        for _ in 0..<25 where !transport.isPreviewStreaming {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let specPreviewFrame = Data([
            0x53, 0x54, 0x43, 0x4D, // "STCM"
            0x01,                   // version 1
            0x02,                   // kind previewBinary
            0x00, 0x00, 0x00, 0x0D, // payload length = 13
            0x00, 0x00, 0x00, 0x07, // sequence = 7
            0x02, 0x80,             // width = 640
            0x01, 0x68,             // height = 360
            0x01,                   // codec = JPEG
            0xFF, 0xD8, 0xFF, 0xD9, // JPEG bytes
        ])
        transport.activeHandle?.deliverRawFramedBytes(specPreviewFrame)
        for _ in 0..<25 where session.previewFramesReceived == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(session.previewFramesReceived == 1)
        #expect(session.latestPreviewJPEG == Data([0xFF, 0xD8, 0xFF, 0xD9]))

        // 5. Hard safety rule: disconnecting controller NEVER sends stopRecording to Android node.
        session.disconnect()
        #expect(transport.isRecording == true)
        #expect(transport.stopCommandsReceived == 0)
        #expect(session.telemetry.recording == .unknown)

        // Reconnect immediately re-syncs active recording & takeID from Android welcome.
        await session.connect()
        #expect(session.linkStatus.isConnected)
        #expect(session.telemetry.recording.isConfirmedRecording)
        #expect(session.activeTakeID == takeID)
        #expect(transport.isRecording == true)

        // 6. Stop with mismatched expectedTakeID is rejected; stop with live takeID succeeds.
        let badStop = await session.stopRecording(expectedTakeID: UUID())
        if case .refused = badStop {
            // Expected refusal due to take_mismatch.
        } else {
            Issue.record("Expected take_mismatch refusal, got \(badStop)")
        }
        #expect(transport.isRecording == true)

        let goodStop = await session.stopRecording()
        #expect(goodStop == .confirmed)
        #expect(transport.isRecording == false)
        #expect(session.telemetry.recording == .stopped)

        session.disconnect()
    }
}
