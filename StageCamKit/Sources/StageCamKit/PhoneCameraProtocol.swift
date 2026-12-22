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

/// Physical rear camera lenses exposed by an iPhone Camera Node.
public enum PhoneCameraLens: String, Codable, Hashable, CaseIterable, Sendable {
    case ultraWide
    case wide
    case telephoto

    public var shortLabel: String {
        switch self {
        case .ultraWide: "0.5x"
        case .wide: "1x"
        case .telephoto: "Tele"
        }
    }

    public var displayName: String {
        switch self {
        case .ultraWide: "Ultra Wide"
        case .wide: "Wide"
        case .telephoto: "Telephoto"
        }
    }

    public var defaultZoomFactor: Double {
        switch self {
        case .ultraWide: 0.5
        case .wide: 1.0
        case .telephoto: 3.0
        }
    }
}

/// Hardware-discovered lens metadata reported by an iPhone Camera Node.
public struct PhoneLensDescriptor: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: PhoneCameraLens { lens }
    public let lens: PhoneCameraLens
    public let displayLabel: String
    public let zoomFactor: Double

    public init(lens: PhoneCameraLens, displayLabel: String? = nil, zoomFactor: Double? = nil) {
        self.lens = lens
        self.displayLabel = displayLabel ?? lens.shortLabel
        self.zoomFactor = zoomFactor ?? lens.defaultZoomFactor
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
        serverPort: UInt16 = PhoneCameraProtocol.defaultPort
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
    }
}

/// Controller -> iPhone Camera Node commands.
/// `startRecording` and `stopRecording` are strictly separate commands — never a toggle.
public enum PhoneCameraCommand: Codable, Equatable, Hashable, Sendable {
    case hello(protocolVersion: Int, controllerID: UUID, controllerName: String, authToken: String?)
    case identifyStatus(requestID: UUID)
    case startRecording(requestID: UUID, requireStopped: Bool = false)
    case stopRecording(requestID: UUID, expectedTakeID: UUID? = nil)
    case selectLens(requestID: UUID, lens: PhoneCameraLens)
    case setFormat(requestID: UUID, resolution: PresetResolution, frameRate: Int)
    case startPreview(requestID: UUID, maxFPS: Int, maxWidth: Int, jpegQuality: Double)
    case stopPreview(requestID: UUID)
    case ping(timestampMs: Int64)

    public var commandName: String {
        switch self {
        case .hello: "hello"
        case .identifyStatus: "identifyStatus"
        case .startRecording: "startRecording"
        case .stopRecording: "stopRecording"
        case .selectLens: "selectLens"
        case .setFormat: "setFormat"
        case .startPreview: "startPreview"
        case .stopPreview: "stopPreview"
        case .ping: "ping"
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
            self = .startRecording(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                requireStopped: try c.decodeIfPresent(Bool.self, forKey: .requireStopped) ?? false
            )
        case "stopRecording":
            self = .stopRecording(
                requestID: try c.decode(UUID.self, forKey: .requestID),
                expectedTakeID: try c.decodeIfPresent(UUID.self, forKey: .expectedTakeID)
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
        case let .hello(protocolVersion, controllerID, controllerName, authToken):
            try c.encode(protocolVersion, forKey: .protocolVersion)
            try c.encode(controllerID, forKey: .controllerID)
            try c.encode(controllerName, forKey: .controllerName)
            try c.encodeIfPresent(authToken, forKey: .authToken)
        case let .identifyStatus(requestID):
            try c.encode(requestID, forKey: .requestID)
        case let .startRecording(requestID, requireStopped):
            try c.encode(requestID, forKey: .requestID)
            if requireStopped {
                try c.encode(true, forKey: .requireStopped)
            }
        case let .stopRecording(requestID, expectedTakeID):
            try c.encode(requestID, forKey: .requestID)
            try c.encodeIfPresent(expectedTakeID, forKey: .expectedTakeID)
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
        }
    }
}

/// iPhone Camera Node -> Controller events.
public enum PhoneCameraEvent: Codable, Equatable, Hashable, Sendable {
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
    case pong(timestampMs: Int64)
    case error(code: String, message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case protocolVersion
        case status
        case requestID
        case command
        case accepted
        case errorCode
        case message
        case timestampMs
        case code
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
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
            self = .pong(timestampMs: try c.decode(Int64.self, forKey: .timestampMs))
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
        case let .pong(timestampMs):
            try c.encode("pong", forKey: .type)
            try c.encode(timestampMs, forKey: .timestampMs)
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
    public static func encodeCommand(_ command: PhoneCameraCommand) throws -> Data {
        let payload = try JSONEncoder().encode(command)
        return try encodeFrame(kind: .controlJSON, payload: payload)
    }

    public static func decodeCommand(_ jsonPayload: Data) throws -> PhoneCameraCommand {
        try JSONDecoder().decode(PhoneCameraCommand.self, from: jsonPayload)
    }

    public static func encodeEvent(_ event: PhoneCameraEvent) throws -> Data {
        let payload = try JSONEncoder().encode(event)
        return try encodeFrame(kind: .controlJSON, payload: payload)
    }

    public static func decodeEvent(_ jsonPayload: Data) throws -> PhoneCameraEvent {
        try JSONDecoder().decode(PhoneCameraEvent.self, from: jsonPayload)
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
