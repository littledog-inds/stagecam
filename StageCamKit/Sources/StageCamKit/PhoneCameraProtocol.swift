import Foundation

/// Clean, MIT-licensed StageCam local-LAN protocol for iPhone Camera Node control, telemetry,
/// and optional low-bitrate live preview over TCP advertised via Bonjour (`_stagecam._tcp`).
///
/// Safety invariants:
/// - `startRecording` and `stopRecording` are strictly separate commands — NEVER a toggle.
/// - Disconnecting or reconnecting a controller never implies or sends `stopRecording`.
/// - Unknown recording state stays `.unknown` on the controller until an explicit `welcome` or
///   `status` frame confirms it.
public enum PhoneCameraProtocol {
    public static let serviceType = "_stagecam._tcp"
    public static let protocolVersion: UInt8 = 1
    /// Optional metadata & clock-sync extension schema version advertised on `PhoneCameraStatus`.
    /// Binary wire framing stays at `protocolVersion = 1` for 100% legacy interoperability.
    public static let metadataExtensionVersion: Int = 1
    public static let defaultPort: UInt16 = 47812
    public static let defaultFragmentIntervalSeconds: Double = 2.0
    public static let frameHeaderLength = 10
    /// Caps inbound frame payloads at 2 MB so malformed/hostile length prefixes never exhaust memory.
    public static let maxFramePayloadBytes = 2 * 1024 * 1024
    /// ASCII "STCM" frame sync header.
    public static let magicBytes: [UInt8] = [0x53, 0x54, 0x43, 0x4D]

    public enum FrameKind: UInt8, Equatable, Sendable {
        case controlJSON = 0x01
        case previewBinary = 0x02
    }
}

/// Physical rear camera lenses exposed by a StageCam Camera Node (iOS or Android).
public enum PhoneCameraLens: String, Codable, Hashable, CaseIterable, Sendable {
    case ultraWide
    case wide
    case telephoto
    case superTelephoto

    public var shortLabel: String {
        switch self {
        case .ultraWide: "0.5x"
        case .wide: "1x"
        case .telephoto: "Tele"
        case .superTelephoto: "5x"
        }
    }

    public var displayName: String {
        switch self {
        case .ultraWide: "Ultra Wide"
        case .wide: "Wide"
        case .telephoto: "Telephoto"
        case .superTelephoto: "Super Telephoto"
        }
    }

    public var defaultZoomFactor: Double {
        switch self {
        case .ultraWide: 0.5
        case .wide: 1.0
        case .telephoto: 3.0
        case .superTelephoto: 5.0
        }
    }
}

/// Hardware-discovered lens metadata reported by a StageCam Camera Node.
public struct PhoneLensDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: PhoneCameraLens { lens }
    public let lens: PhoneCameraLens
    public let displayLabel: String
    public let zoomFactor: Double
    /// Optional platform camera identifier (e.g. Android Camera2 physical camera ID `"2"`, `"5"`, `"6"`).
    public let physicalCameraID: String?
    /// Optional 35 mm equivalent focal length in millimeters (e.g. `13`, `24`, `70`, `120`).
    public let focalLengthEquivalentMm: Int?
    /// Optional hardware-reported horizontal video field of view in degrees (`activeFormat.videoFieldOfView`).
    public let videoFieldOfViewDegrees: Double?

    public init(
        lens: PhoneCameraLens,
        displayLabel: String? = nil,
        zoomFactor: Double? = nil,
        physicalCameraID: String? = nil,
        focalLengthEquivalentMm: Int? = nil,
        videoFieldOfViewDegrees: Double? = nil
    ) {
        self.lens = lens
        self.displayLabel = displayLabel ?? lens.shortLabel
        self.zoomFactor = zoomFactor ?? lens.defaultZoomFactor
        self.physicalCameraID = physicalCameraID
        self.focalLengthEquivalentMm = focalLengthEquivalentMm
        self.videoFieldOfViewDegrees = videoFieldOfViewDegrees.flatMap { ($0.isFinite && $0 > 0 && $0 < 180) ? $0 : nil }
    }
}

/// Operating system family reported by a StageCam Camera Node (optional in protocol v1).
public enum PhoneNodePlatform: String, Codable, Equatable, Hashable, Sendable {
    case ios
    case android
    case unknown

    public init(from decoder: any Decoder) throws {
        let single = try decoder.singleValueContainer()
        let raw = try single.decode(String.self).lowercased()
        switch raw {
        case "ios": self = .ios
        case "android": self = .android
        default: self = .unknown
        }
    }
}

/// Result of LAN 4-timestamp NTP / RecSync-style clock alignment (`nodeTime ≈ controllerTime + offsetMs`).
public struct PhoneClockSyncEstimate: Equatable, Hashable, Sendable {
    /// Estimated clock offset in milliseconds (`nodeClock - controllerClock`).
    public let offsetMs: Double
    /// Best (minimum) observed round-trip network delay in milliseconds, excluding node processing time.
    public let roundTripMs: Int64
    /// Symmetric upper bound on synchronization error (`roundTripMs / 2.0`).
    public let uncertaintyMs: Double
    /// Number of valid samples currently retained in the sliding window.
    public let sampleCount: Int

    public init(offsetMs: Double, roundTripMs: Int64, uncertaintyMs: Double, sampleCount: Int) {
        self.offsetMs = offsetMs
        self.roundTripMs = roundTripMs
        self.uncertaintyMs = uncertaintyMs
        self.sampleCount = sampleCount
    }
}

/// Sliding-window minimum-RTT LAN clock offset estimator using NTP / RecSync-android 4-timestamp exchange:
/// controller send `t1`, node receive `t2`, node transmit `t3`, controller receive `t4`.
public struct PhoneClockSyncEstimator: Sendable {
    public struct Sample: Equatable, Hashable, Sendable {
        public let offsetMs: Double
        public let roundTripMs: Int64
    }

    public let maxSamples: Int
    private var samples: [Sample] = []

    public init(maxSamples: Int = 8) {
        self.maxSamples = max(1, maxSamples)
    }

    public mutating func reset() {
        samples.removeAll(keepingCapacity: false)
    }

    /// Records one 4-timestamp exchange and returns the updated minimum-RTT estimate,
    /// or `nil` if the timestamps are invalid or overflow signed 64-bit arithmetic.
    @discardableResult
    public mutating func recordExchange(
        t1ControllerSendMs: Int64,
        t2NodeReceiveMs: Int64,
        t3NodeTransmitMs: Int64,
        t4ControllerReceiveMs: Int64
    ) -> PhoneClockSyncEstimate? {
        guard t4ControllerReceiveMs >= t1ControllerSendMs,
              t3NodeTransmitMs >= t2NodeReceiveMs
        else { return nil }

        let (totalElapsed, elapsedOverflow) = t4ControllerReceiveMs.subtractingReportingOverflow(t1ControllerSendMs)
        let (nodeProcessing, processingOverflow) = t3NodeTransmitMs.subtractingReportingOverflow(t2NodeReceiveMs)
        let (d1, d1Overflow) = t2NodeReceiveMs.subtractingReportingOverflow(t1ControllerSendMs)
        let (d2, d2Overflow) = t3NodeTransmitMs.subtractingReportingOverflow(t4ControllerReceiveMs)
        guard !elapsedOverflow, !processingOverflow, !d1Overflow, !d2Overflow,
              totalElapsed >= 0, nodeProcessing >= 0
        else { return nil }

        let rtt = max(Int64(0), totalElapsed - nodeProcessing)
        // Offset = ((t2 - t1) + (t3 - t4)) / 2  =>  nodeClock ≈ controllerClock + offset
        let offset = (Double(d1) + Double(d2)) / 2.0
        guard offset.isFinite else { return nil }

        samples.append(Sample(offsetMs: offset, roundTripMs: rtt))
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
        return currentEstimate
    }

    /// Best estimate chosen from the sample with minimum RTT (rejects asymmetric Wi-Fi jitter spikes).
    public var currentEstimate: PhoneClockSyncEstimate? {
        guard let best = samples.min(by: { $0.roundTripMs < $1.roundTripMs }) else { return nil }
        return PhoneClockSyncEstimate(
            offsetMs: best.offsetMs,
            roundTripMs: best.roundTripMs,
            uncertaintyMs: Double(best.roundTripMs) / 2.0,
            sampleCount: samples.count
        )
    }
}

/// Platform-neutral thermal state reported by the iPhone Camera Node.
public enum PhoneThermalState: String, Codable, Equatable, Hashable, Comparable, Sendable {
    case nominal
    case fair
    case serious
    case critical

    private var rank: Int {
        switch self {
        case .nominal: 0
        case .fair: 1
        case .serious: 2
        case .critical: 3
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rank < rhs.rank
    }

    public var previewLevel: PreviewThermalLevel {
        switch self {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        }
    }

    public static var current: Self {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: .nominal
        case .fair: .fair
        case .serious: .serious
        case .critical: .critical
        @unknown default: .fair
        }
    }
}

/// Codec tag for binary preview frames sent over the LAN link (`FrameKind.previewBinary`).
public enum PhonePreviewCodec: UInt8, Codable, Equatable, Hashable, Sendable {
    case jpeg = 1
    case hevcAnnexB = 2
    case avcAnnexB = 3
}

/// Low-bitrate preview frame pushed from the iPhone Camera Node when preview is active.
public struct PhonePreviewFrame: Equatable, Hashable, Sendable {
    public static let binaryHeaderLength = 9 // seq(4) + width(2) + height(2) + codec(1)

    public let sequence: UInt32
    public let width: UInt16
    public let height: UInt16
    public let codec: PhonePreviewCodec
    public let data: Data

    public init(
        sequence: UInt32,
        width: UInt16,
        height: UInt16,
        codec: PhonePreviewCodec = .jpeg,
        data: Data
    ) {
        self.sequence = sequence
        self.width = width
        self.height = height
        self.codec = codec
        self.data = data
    }
}

/// Authoritative telemetry snapshot pushed from the iPhone Camera Node.
public struct PhoneCameraStatus: Codable, Equatable, Hashable, Sendable {
    public let nodeID: UUID
    public let deviceName: String
    public let modelName: String
    public let osVersion: String
    public let isRecording: Bool
    public let recordingElapsedSeconds: Int?
    public let activeTakeID: UUID?
    public let activeLens: PhoneCameraLens
    public let availableLenses: [PhoneLensDescriptor]
    public let resolution: PresetResolution
    public let frameRate: Double
    public let movieFragmentIntervalSeconds: Double
    public let batteryPercent: Int?
    public let isCharging: Bool?
    public let storageFreeMB: Int?
    public let storageTotalMB: Int?
    public let recordRemainingSeconds: Int?
    public let thermalState: PhoneThermalState
    public let timecode: String?
    public let audioLeftDBFS: Double?
    public let audioRightDBFS: Double?
    public let isPreviewStreaming: Bool
    public let serverPort: UInt16
    /// Optional platform identifier (`"ios"` / `"android"`). Omitted by legacy v1 nodes.
    public let platform: PhoneNodePlatform?
    /// Optional node-reported LAN clock offset (`nodeClock - controllerClock`) in milliseconds.
    public let clockOffsetMs: Double?
    /// Optional clock alignment uncertainty bound (`RTT / 2`) in milliseconds.
    public let clockUncertaintyMs: Double?
    /// Optional local recording container descriptor (e.g. `"mov"`, `"fmp4"`, `"mp4-segmented"`).
    public let containerFormat: String?
    /// Optional hardware video codec descriptor (e.g. `"hevc"`, `"h264"`).
    public let videoCodec: String?
    /// Optional microphone availability flag (`false` when recording/standing by without audio input).
    public let isAudioAvailable: Bool?
    /// Optional persistent operator alert (e.g. unexpected early recording stop with partial file saved).
    public let recordingAlert: String?
    /// Optional versioned metadata/cue/clock-sync protocol extension supported by this node.
    /// Legacy v1 nodes omit this field (`nil`), so controllers stay 100% wire-compatible.
    public let metadataExtensionVersion: Int?
    /// Optional live hardware optics & color pipeline snapshot reported by the node.
    public let optics: PhoneNodeOpticsSnapshot?
    /// Optional active audio input route snapshot reported by the node (never includes port UIDs).
    public let audioRoute: PhoneNodeAudioRouteSnapshot?
    /// Optional count of finalized clips queued for post-stop QuickTime stamping on the node.
    public let pendingStampCount: Int?

    public init(
        nodeID: UUID,
        deviceName: String,
        modelName: String,
        osVersion: String,
        isRecording: Bool,
        recordingElapsedSeconds: Int? = nil,
        activeTakeID: UUID? = nil,
        activeLens: PhoneCameraLens = .wide,
        availableLenses: [PhoneLensDescriptor] = [PhoneLensDescriptor(lens: .wide)],
        resolution: PresetResolution = .p4K,
        frameRate: Double = 30.0,
        movieFragmentIntervalSeconds: Double = PhoneCameraProtocol.defaultFragmentIntervalSeconds,
        batteryPercent: Int? = nil,
        isCharging: Bool? = nil,
        storageFreeMB: Int? = nil,
        storageTotalMB: Int? = nil,
        recordRemainingSeconds: Int? = nil,
        thermalState: PhoneThermalState = .nominal,
        timecode: String? = nil,
        audioLeftDBFS: Double? = nil,
        audioRightDBFS: Double? = nil,
        isPreviewStreaming: Bool = false,
        serverPort: UInt16 = PhoneCameraProtocol.defaultPort,
        platform: PhoneNodePlatform? = nil,
        clockOffsetMs: Double? = nil,
        clockUncertaintyMs: Double? = nil,
        containerFormat: String? = nil,
        videoCodec: String? = nil,
        isAudioAvailable: Bool? = nil,
        recordingAlert: String? = nil,
        metadataExtensionVersion: Int? = nil,
        optics: PhoneNodeOpticsSnapshot? = nil,
        audioRoute: PhoneNodeAudioRouteSnapshot? = nil,
        pendingStampCount: Int? = nil
    ) {
        self.nodeID = nodeID
        self.deviceName = deviceName
        self.modelName = modelName
        self.osVersion = osVersion
        self.isRecording = isRecording
        self.recordingElapsedSeconds = recordingElapsedSeconds
        self.activeTakeID = activeTakeID
        self.activeLens = activeLens
        self.availableLenses = availableLenses
        self.resolution = resolution
        self.frameRate = frameRate
        self.movieFragmentIntervalSeconds = movieFragmentIntervalSeconds
        self.batteryPercent = batteryPercent
        self.isCharging = isCharging
        self.storageFreeMB = storageFreeMB
        self.storageTotalMB = storageTotalMB
        self.recordRemainingSeconds = recordRemainingSeconds
        self.thermalState = thermalState
        self.timecode = timecode
        self.audioLeftDBFS = audioLeftDBFS
        self.audioRightDBFS = audioRightDBFS
        self.isPreviewStreaming = isPreviewStreaming
        self.serverPort = serverPort
        self.platform = platform
        self.clockOffsetMs = clockOffsetMs
        self.clockUncertaintyMs = clockUncertaintyMs
        self.containerFormat = containerFormat
        self.videoCodec = videoCodec
        self.isAudioAvailable = isAudioAvailable
        self.recordingAlert = recordingAlert
        self.metadataExtensionVersion = metadataExtensionVersion
        self.optics = optics
        self.audioRoute = audioRoute
        self.pendingStampCount = pendingStampCount
    }
}

/// Controller -> iPhone Camera Node commands.
/// `startRecording` and `stopRecording` are strictly separate commands — never a toggle.
public enum PhoneCameraCommand: Codable, Equatable, Hashable, Sendable {
    case probeIdentity(requestID: UUID)
    case hello(protocolVersion: Int, controllerID: UUID, controllerName: String, authToken: String?)
    case identifyStatus(requestID: UUID)
    case startRecording(
        requestID: UUID,
        requireStopped: Bool = false,
        takeContext: PhoneNodeTakeContext? = nil
    )
    case stopRecording(
        requestID: UUID,
        expectedTakeID: UUID? = nil,
        clockObservation: PhoneClockObservation? = nil
    )
    case selectLens(requestID: UUID, lens: PhoneCameraLens)
    case setFormat(requestID: UUID, resolution: PresetResolution, frameRate: Int)
    case startPreview(requestID: UUID, maxFPS: Int, maxWidth: Int, jpegQuality: Double)
    case stopPreview(requestID: UUID)
    case ping(timestampMs: Int64)
    /// Optional metadata extension: reconciles take identity + idempotent UUID cues across reconnects.
    case syncTakeContext(
        requestID: UUID,
        takeContext: PhoneNodeTakeContext,
        cues: [PhoneNodeCuePayload] = [],
        expectedTakeID: UUID? = nil
    )
    /// Optional metadata extension: delivers one idempotent UUID song/highlight/mark cue while recording.
    case recordCue(requestID: UUID, cue: PhoneNodeCuePayload, expectedTakeID: UUID? = nil)
    /// Optional metadata extension: delivers a LAN clock offset + uncertainty observation.
    case clockSync(requestID: UUID, observation: PhoneClockObservation, expectedTakeID: UUID? = nil)

    public var commandName: String {
        switch self {
        case .probeIdentity: "probeIdentity"
        case .hello: "hello"
        case .identifyStatus: "identifyStatus"
        case .startRecording: "startRecording"
        case .stopRecording: "stopRecording"
        case .selectLens: "selectLens"
        case .setFormat: "setFormat"
        case .startPreview: "startPreview"
        case .stopPreview: "stopPreview"
        case .ping: "ping"
        case .syncTakeContext: "syncTakeContext"
        case .recordCue: "recordCue"
        case .clockSync: "clockSync"
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type
        case protocolVersion
        case controllerID
        case controllerName
        case authToken
        case requestID
        case requireStopped
        case expectedTakeID
        case takeContext
        case clockObservation
        case cues
        case cue
        case observation
        case lens
        case resolution
        case frameRate
        case maxFPS
        case maxWidth
        case jpegQuality
        case timestampMs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "probeIdentity":
            self = .probeIdentity(requestID: try c.decode(UUID.self, forKey: .requestID))
        case "hello":
            self = .hello(
                protocolVersion: try c.decode(Int.self, forKey: .protocolVersion),
                controllerID: try c.decode(UUID.self, forKey: .controllerID),
                controllerName: try c.decode(String.self, forKey: .controllerName),
                authToken: try c.decodeIfPresent(String.self, forKey: .authToken)
            )
        case "identifyStatus":
            self = .identifyStatus(requestID: try c.decode(UUID.self, forKey: .requestID))
        case "startRecording":
            // Metadata errors MUST NEVER prevent `startRecording` from decoding and executing.
            let optionalTakeContext = (try? c.decodeIfPresent(PhoneNodeTakeContext.self, forKey: .takeContext)) ?? nil
            self = .startRecording(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                requireStopped: try c.decodeIfPresent(Bool.self, forKey: .requireStopped) ?? false,
                takeContext: optionalTakeContext
            )
        case "stopRecording":
            // Clock-sync payload errors MUST NEVER prevent `stopRecording` from decoding and executing.
            let optionalClockObs = (try? c.decodeIfPresent(PhoneClockObservation.self, forKey: .clockObservation)) ?? nil
            self = .stopRecording(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                expectedTakeID: try c.decodeIfPresent(UUID.self, forKey: .expectedTakeID),
                clockObservation: optionalClockObs
            )
        case "selectLens":
            self = .selectLens(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                lens: try c.decode(PhoneCameraLens.self, forKey: .lens)
            )
        case "setFormat":
            self = .setFormat(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                resolution: try c.decode(PresetResolution.self, forKey: .resolution),
                frameRate: try c.decode(Int.self, forKey: .frameRate)
            )
        case "startPreview":
            self = .startPreview(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                maxFPS: try c.decode(Int.self, forKey: .maxFPS),
                maxWidth: try c.decode(Int.self, forKey: .maxWidth),
                jpegQuality: try c.decode(Double.self, forKey: .jpegQuality)
            )
        case "stopPreview":
            self = .stopPreview(requestID: try c.decode(UUID.self, forKey: .requestID))
        case "ping":
            self = .ping(timestampMs: try c.decode(Int64.self, forKey: .timestampMs))
        case "syncTakeContext":
            self = .syncTakeContext(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                takeContext: try c.decode(PhoneNodeTakeContext.self, forKey: .takeContext),
                cues: try c.decodeIfPresent([PhoneNodeCuePayload].self, forKey: .cues) ?? [],
                expectedTakeID: try c.decodeIfPresent(UUID.self, forKey: .expectedTakeID)
            )
        case "recordCue":
            self = .recordCue(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                cue: try c.decode(PhoneNodeCuePayload.self, forKey: .cue),
                expectedTakeID: try c.decodeIfPresent(UUID.self, forKey: .expectedTakeID)
            )
        case "clockSync":
            self = .clockSync(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                observation: try c.decode(PhoneClockObservation.self, forKey: .observation),
                expectedTakeID: try c.decodeIfPresent(UUID.self, forKey: .expectedTakeID)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown PhoneCameraCommand type: \(type)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(commandName, forKey: .type)
        switch self {
        case let .probeIdentity(requestID):
            try c.encode(requestID, forKey: .requestID)
        case let .hello(protocolVersion, controllerID, controllerName, authToken):
            try c.encode(protocolVersion, forKey: .protocolVersion)
            try c.encode(controllerID, forKey: .controllerID)
            try c.encode(controllerName, forKey: .controllerName)
            try c.encodeIfPresent(authToken, forKey: .authToken)
        case let .identifyStatus(requestID):
            try c.encode(requestID, forKey: .requestID)
        case let .startRecording(requestID, requireStopped, takeContext):
            try c.encode(requestID, forKey: .requestID)
            if requireStopped {
                try c.encode(true, forKey: .requireStopped)
            }
            try c.encodeIfPresent(takeContext, forKey: .takeContext)
        case let .stopRecording(requestID, expectedTakeID, clockObservation):
            try c.encode(requestID, forKey: .requestID)
            try c.encodeIfPresent(expectedTakeID, forKey: .expectedTakeID)
            try c.encodeIfPresent(clockObservation, forKey: .clockObservation)
        case let .selectLens(requestID, lens):
            try c.encode(requestID, forKey: .requestID)
            try c.encode(lens, forKey: .lens)
        case let .setFormat(requestID, resolution, frameRate):
            try c.encode(requestID, forKey: .requestID)
            try c.encode(resolution, forKey: .resolution)
            try c.encode(frameRate, forKey: .frameRate)
        case let .startPreview(requestID, maxFPS, maxWidth, jpegQuality):
            try c.encode(requestID, forKey: .requestID)
            try c.encode(maxFPS, forKey: .maxFPS)
            try c.encode(maxWidth, forKey: .maxWidth)
            try c.encode(jpegQuality, forKey: .jpegQuality)
        case let .stopPreview(requestID):
            try c.encode(requestID, forKey: .requestID)
        case let .ping(timestampMs):
            try c.encode(timestampMs, forKey: .timestampMs)
        case let .syncTakeContext(requestID, takeContext, cues, expectedTakeID):
            try c.encode(requestID, forKey: .requestID)
            try c.encode(takeContext, forKey: .takeContext)
            if !cues.isEmpty {
                try c.encode(cues, forKey: .cues)
            }
            try c.encodeIfPresent(expectedTakeID, forKey: .expectedTakeID)
        case let .recordCue(requestID, cue, expectedTakeID):
            try c.encode(requestID, forKey: .requestID)
            try c.encode(cue, forKey: .cue)
            try c.encodeIfPresent(expectedTakeID, forKey: .expectedTakeID)
        case let .clockSync(requestID, observation, expectedTakeID):
            try c.encode(requestID, forKey: .requestID)
            try c.encode(observation, forKey: .observation)
            try c.encodeIfPresent(expectedTakeID, forKey: .expectedTakeID)
        }
    }
}

/// Camera Node -> Controller events.
public enum PhoneCameraEvent: Codable, Equatable, Hashable, Sendable {
    case identity(requestID: UUID, nodeID: UUID, deviceName: String, protocolVersion: Int)
    case welcome(protocolVersion: Int, status: PhoneCameraStatus)
    case status(PhoneCameraStatus)
    case commandReply(
        requestID: UUID,
        command: String,
        accepted: Bool,
        errorCode: String?,
        message: String?,
        status: PhoneCameraStatus?
    )
    /// Echoes the controller's `timestampMs` (`t1`) and optionally attaches node receive (`t2`) and
    /// node transmit (`t3`) epoch millisecond timestamps for NTP / RecSync-style LAN clock alignment.
    case pong(
        timestampMs: Int64,
        nodeReceiveTimestampMs: Int64? = nil,
        nodeTransmitTimestampMs: Int64? = nil
    )
    case error(code: String, message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case protocolVersion
        case nodeID
        case deviceName
        case status
        case requestID
        case command
        case accepted
        case errorCode
        case message
        case timestampMs
        case nodeReceiveTimestampMs
        case nodeTransmitTimestampMs
        case code
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "identity":
            self = .identity(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                nodeID: try c.decode(UUID.self, forKey: .nodeID),
                deviceName: try c.decode(String.self, forKey: .deviceName),
                protocolVersion: try c.decode(Int.self, forKey: .protocolVersion)
            )
        case "welcome":
            self = .welcome(
                protocolVersion: try c.decode(Int.self, forKey: .protocolVersion),
                status: try c.decode(PhoneCameraStatus.self, forKey: .status)
            )
        case "status":
            self = .status(try c.decode(PhoneCameraStatus.self, forKey: .status))
        case "commandReply":
            self = .commandReply(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                command: try c.decode(String.self, forKey: .command),
                accepted: try c.decode(Bool.self, forKey: .accepted),
                errorCode: try c.decodeIfPresent(String.self, forKey: .errorCode),
                message: try c.decodeIfPresent(String.self, forKey: .message),
                status: try c.decodeIfPresent(PhoneCameraStatus.self, forKey: .status)
            )
        case "pong":
            self = .pong(
                timestampMs: try c.decode(Int64.self, forKey: .timestampMs),
                nodeReceiveTimestampMs: try c.decodeIfPresent(Int64.self, forKey: .nodeReceiveTimestampMs),
                nodeTransmitTimestampMs: try c.decodeIfPresent(Int64.self, forKey: .nodeTransmitTimestampMs)
            )
        case "error":
            self = .error(
                code: try c.decode(String.self, forKey: .code),
                message: try c.decode(String.self, forKey: .message)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "Unknown PhoneCameraEvent type: \(type)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .identity(requestID, nodeID, deviceName, protocolVersion):
            try c.encode("identity", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(nodeID, forKey: .nodeID)
            try c.encode(deviceName, forKey: .deviceName)
            try c.encode(protocolVersion, forKey: .protocolVersion)
        case let .welcome(protocolVersion, status):
            try c.encode("welcome", forKey: .type)
            try c.encode(protocolVersion, forKey: .protocolVersion)
            try c.encode(status, forKey: .status)
        case let .status(status):
            try c.encode("status", forKey: .type)
            try c.encode(status, forKey: .status)
        case let .commandReply(requestID, command, accepted, errorCode, message, status):
            try c.encode("commandReply", forKey: .type)
            try c.encode(requestID, forKey: .requestID)
            try c.encode(command, forKey: .command)
            try c.encode(accepted, forKey: .accepted)
            try c.encodeIfPresent(errorCode, forKey: .errorCode)
            try c.encodeIfPresent(message, forKey: .message)
            try c.encodeIfPresent(status, forKey: .status)
        case let .pong(timestampMs, nodeReceiveTimestampMs, nodeTransmitTimestampMs):
            try c.encode("pong", forKey: .type)
            try c.encode(timestampMs, forKey: .timestampMs)
            try c.encodeIfPresent(nodeReceiveTimestampMs, forKey: .nodeReceiveTimestampMs)
            try c.encodeIfPresent(nodeTransmitTimestampMs, forKey: .nodeTransmitTimestampMs)
        case let .error(code, message):
            try c.encode("error", forKey: .type)
            try c.encode(code, forKey: .code)
            try c.encode(message, forKey: .message)
        }
    }
}

/// Decoded wire frame from the TCP stream.
public enum PhoneCameraWireFrame: Equatable, Sendable {
    case controlJSON(Data)
    case preview(PhonePreviewFrame)
}

public enum PhoneCameraFrameError: Error, Equatable, LocalizedError, Sendable {
    case invalidMagic
    case unsupportedVersion(UInt8)
    case unknownFrameKind(UInt8)
    case payloadTooLarge(Int)
    case malformedPreviewFrame

    public var errorDescription: String? {
        switch self {
        case .invalidMagic:
            "Invalid StageCam LAN frame magic header."
        case .unsupportedVersion(let v):
            "Unsupported StageCam LAN protocol version \(v)."
        case .unknownFrameKind(let k):
            "Unknown StageCam LAN frame kind 0x\(String(k, radix: 16))."
        case .payloadTooLarge(let size):
            "StageCam LAN frame payload (\(size) bytes) exceeds safety limit."
        case .malformedPreviewFrame:
            "Malformed binary preview frame."
        }
    }
}

/// Length-prefixed binary framing codec for TCP control and preview streams.
public enum PhoneCameraFrameCodec {
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, enc in
            var container = enc.singleValueContainer()
            try container.encode(ShowTakeISO8601Codec.formatFractional(date))
        }
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { dec in
            let container = try dec.singleValueContainer()
            if let iso = try? container.decode(String.self),
               let parsed = ShowTakeISO8601Codec.parse(iso)
            {
                return parsed
            }
            if let refSeconds = try? container.decode(Double.self), refSeconds.isFinite {
                return Date(timeIntervalSinceReferenceDate: refSeconds)
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string or reference timestamp."
            )
        }
        return decoder
    }

    public static func encodeCommand(_ command: PhoneCameraCommand) throws -> Data {
        let payload = try makeEncoder().encode(command)
        return try encodeFrame(kind: .controlJSON, payload: payload)
    }

    public static func decodeCommand(_ jsonPayload: Data) throws -> PhoneCameraCommand {
        try makeDecoder().decode(PhoneCameraCommand.self, from: jsonPayload)
    }

    public static func encodeEvent(_ event: PhoneCameraEvent) throws -> Data {
        let payload = try makeEncoder().encode(event)
        return try encodeFrame(kind: .controlJSON, payload: payload)
    }

    public static func decodeEvent(_ jsonPayload: Data) throws -> PhoneCameraEvent {
        try makeDecoder().decode(PhoneCameraEvent.self, from: jsonPayload)
    }

    public static func encodePreview(_ frame: PhonePreviewFrame) throws -> Data {
        var payload = Data(capacity: PhonePreviewFrame.binaryHeaderLength + frame.data.count)
        var seqBE = frame.sequence.bigEndian
        var wBE = frame.width.bigEndian
        var hBE = frame.height.bigEndian
        withUnsafeBytes(of: &seqBE) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &wBE) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &hBE) { payload.append(contentsOf: $0) }
        payload.append(frame.codec.rawValue)
        payload.append(frame.data)
        return try encodeFrame(kind: .previewBinary, payload: payload)
    }

    public static func decodePreview(_ payload: Data) throws -> PhonePreviewFrame {
        guard payload.count >= PhonePreviewFrame.binaryHeaderLength else {
            throw PhoneCameraFrameError.malformedPreviewFrame
        }
        let b0 = payload.startIndex
        let seq: UInt32 = (UInt32(payload[b0]) << 24)
            | (UInt32(payload[b0 + 1]) << 16)
            | (UInt32(payload[b0 + 2]) << 8)
            | UInt32(payload[b0 + 3])
        let width: UInt16 = (UInt16(payload[b0 + 4]) << 8) | UInt16(payload[b0 + 5])
        let height: UInt16 = (UInt16(payload[b0 + 6]) << 8) | UInt16(payload[b0 + 7])
        guard let codec = PhonePreviewCodec(rawValue: payload[b0 + 8]) else {
            throw PhoneCameraFrameError.malformedPreviewFrame
        }
        let body = payload.subdata(in: (b0 + PhonePreviewFrame.binaryHeaderLength)..<payload.endIndex)
        guard !body.isEmpty else {
            throw PhoneCameraFrameError.malformedPreviewFrame
        }
        return PhonePreviewFrame(sequence: seq, width: width, height: height, codec: codec, data: body)
    }

    public static func encodeFrame(kind: PhoneCameraProtocol.FrameKind, payload: Data) throws -> Data {
        guard payload.count <= PhoneCameraProtocol.maxFramePayloadBytes else {
            throw PhoneCameraFrameError.payloadTooLarge(payload.count)
        }
        var out = Data(capacity: PhoneCameraProtocol.frameHeaderLength + payload.count)
        out.append(contentsOf: PhoneCameraProtocol.magicBytes)
        out.append(PhoneCameraProtocol.protocolVersion)
        out.append(kind.rawValue)
        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

/// Incremental TCP stream decoder handling arbitrary chunk boundaries and coalesced frames.
public struct PhoneCameraFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }

    public mutating func append(_ chunk: Data) throws -> [PhoneCameraWireFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)

        var frames: [PhoneCameraWireFrame] = []
        while buffer.count >= PhoneCameraProtocol.frameHeaderLength {
            let start = buffer.startIndex
            guard buffer[start] == PhoneCameraProtocol.magicBytes[0],
                  buffer[start + 1] == PhoneCameraProtocol.magicBytes[1],
                  buffer[start + 2] == PhoneCameraProtocol.magicBytes[2],
                  buffer[start + 3] == PhoneCameraProtocol.magicBytes[3]
            else {
                buffer.removeAll(keepingCapacity: false)
                throw PhoneCameraFrameError.invalidMagic
            }

            let version = buffer[start + 4]
            guard version == PhoneCameraProtocol.protocolVersion else {
                buffer.removeAll(keepingCapacity: false)
                throw PhoneCameraFrameError.unsupportedVersion(version)
            }

            let rawKind = buffer[start + 5]
            guard let kind = PhoneCameraProtocol.FrameKind(rawValue: rawKind) else {
                buffer.removeAll(keepingCapacity: false)
                throw PhoneCameraFrameError.unknownFrameKind(rawKind)
            }

            let payloadLength = Int(
                (UInt32(buffer[start + 6]) << 24)
                    | (UInt32(buffer[start + 7]) << 16)
                    | (UInt32(buffer[start + 8]) << 8)
                    | UInt32(buffer[start + 9])
            )
            guard payloadLength <= PhoneCameraProtocol.maxFramePayloadBytes else {
                buffer.removeAll(keepingCapacity: false)
                throw PhoneCameraFrameError.payloadTooLarge(payloadLength)
            }

            let totalFrameLength = PhoneCameraProtocol.frameHeaderLength + payloadLength
            guard buffer.count >= totalFrameLength else {
                break
            }

            let payloadStart = start + PhoneCameraProtocol.frameHeaderLength
            let payloadEnd = start + totalFrameLength
            let payload = Data(buffer[payloadStart..<payloadEnd])
            buffer.removeFirst(totalFrameLength)

            switch kind {
            case .controlJSON:
                frames.append(.controlJSON(payload))
            case .previewBinary:
                let preview = try PhoneCameraFrameCodec.decodePreview(payload)
                frames.append(.preview(preview))
            }
        }
        return frames
    }
}

/// Constant-time comparison helper for optional LAN node passcodes/tokens.
public enum PhoneCameraAuth {
    public static func tokensMatch(expected: String?, provided: String?) -> Bool {
        let trimmedExpected = expected?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedExpected.isEmpty {
            return true
        }
        let trimmedProvided = provided?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let a = Array(trimmedExpected.utf8)
        let b = Array(trimmedProvided.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }
}
