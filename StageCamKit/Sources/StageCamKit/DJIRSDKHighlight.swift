import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

// MARK: - R SDK (0xAA) CRC-16 & CRC-32

/// Pure Swift CRC-16 and CRC-32 calculators for DJI R SDK (`0xAA`) frames.
///
/// Exact parameters verified against `dji-sdk/Osmo-GPS-Controller-Demo` and
/// `retweakeverything/osmo-action-remote`:
/// - CRC-16: reflected polynomial `0xA001` (ARC), init `0x3AA3`, no final XOR.
/// - CRC-32: reflected polynomial `0xEDB88320`, init `0x00003AA3`, no final XOR.
public enum DJIRSDKCRC {
    public static let crc16Init: UInt16 = 0x3AA3
    public static let crc16Poly: UInt16 = 0xA001
    public static let crc32Init: UInt32 = 0x0000_3AA3
    public static let crc32Poly: UInt32 = 0xEDB8_8320

    public static func crc16(_ bytes: [UInt8]) -> UInt16 {
        crc16(bytes[...])
    }

    public static func crc16(_ bytes: ArraySlice<UInt8>) -> UInt16 {
        var crc = crc16Init
        for byte in bytes {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ crc16Poly
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    public static func crc32(_ bytes: [UInt8]) -> UInt32 {
        crc32(bytes[...])
    }

    public static func crc32(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc = crc32Init
        for byte in bytes {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ crc32Poly
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }
}

// MARK: - Wire Constants

/// Wire constants for recording-only DJI R SDK (`0xAA`) highlight mirroring and
/// DUML `0x02/0xFF` (`PullHighLightAction`) clip highlight readback.
public enum DJIRSDKHighlightWire {
    /// R SDK Start of Frame magic byte.
    public static let sof: UInt8 = 0xAA
    /// Minimum R SDK frame length carrying `cmdSet` + `cmdId`:
    /// `SOF(1) + Ver/Len(2) + CmdType(1) + ENC(1) + RES(3) + SEQ(2) + CRC16(2) + CmdSet(1) + CmdID(1) + CRC32(4)`.
    public static let minimumFrameLength = 18
    /// Maximum R SDK total frame length representable in the 10-bit length field (`0x03FF`).
    public static let maximumFrameLength = 1023

    /// R SDK command type: command frame, no response expected (`0x00`).
    public static let cmdTypeNoResponse: UInt8 = 0x00
    /// R SDK key-event command set (`0x00`) and command ID (`0x11`).
    public static let cmdSetKeyEvent: UInt8 = 0x00
    public static let cmdIdKeyEvent: UInt8 = 0x11
    /// Short Quick Switch key press payload: key `0x02`, mode `0x01` (short press), value `0x0000`.
    /// Drops a highlight diamond ONLY while recording; switches shooting modes when idle!
    public static let shortQuickSwitchPayload: [UInt8] = [0x02, 0x01, 0x00, 0x00]

    /// DUML `PullHighLightAction` command set (`0x02`) and command ID (`0xFF`).
    public static let pullHighlightCmdSet: UInt8 = 0x02
    public static let pullHighlightCmdId: UInt8 = 0xFF
    /// Fixed 4-byte expansion header for `PullHighLightAction` (`40 2F 00 01`).
    public static let pullHighlightHeader: [UInt8] = [0x40, 0x2F, 0x00, 0x01]
    /// Fixed 4-byte request length field (`0B 00 00 00`).
    public static let pullHighlightRequestLengthBytes: [UInt8] = [0x0B, 0x00, 0x00, 0x00]
    /// Minimum valid `0x02/0xFF` reply payload length (`status + header(4) + len(4) + handle(4) + count(1) + pad(1)`).
    public static let pullHighlightReplyHeaderLength = 15
    /// Fixed body prefix bytes after `len` (`handle(4) + count(1) + pad(1)`).
    public static let pullHighlightMinimumBodyPrefixLength = 6
    /// Byte offset of highlight count (`u8`) in `0x02/0xFF` reply payload.
    public static let pullHighlightCountOffset = 13
    /// Byte offset of the first mark's `startTimeMs: u32-LE` in `0x02/0xFF` reply payload.
    public static let pullHighlightFirstMarkOffset = 16
    /// Byte stride between successive highlight marks (`0x00 + startTimeMs: u32-LE`).
    public static let pullHighlightMarkStride = 5

    /// Maximum age of a `.recording` telemetry confirmation before highlight emission is refused.
    public static let defaultMaxRecordingTelemetryAge: Duration = .milliseconds(1500)
}

// MARK: - R SDK (0xAA) Frame Model & Codec

/// Decoded or constructible DJI R SDK (`0xAA`) binary protocol frame.
public struct DJIRSDKFrame: Equatable, Hashable, Sendable {
    public var version: UInt8
    public var cmdType: UInt8
    public var encryption: UInt8
    public var reserved0: UInt8
    public var reserved1: UInt8
    public var reserved2: UInt8
    public var seq: UInt16
    public var cmdSet: UInt8
    public var cmdId: UInt8
    public var payload: [UInt8]

    public init(
        version: UInt8 = 0,
        cmdType: UInt8 = DJIRSDKHighlightWire.cmdTypeNoResponse,
        encryption: UInt8 = 0,
        reserved0: UInt8 = 0,
        reserved1: UInt8 = 0,
        reserved2: UInt8 = 0,
        seq: UInt16 = 0,
        cmdSet: UInt8,
        cmdId: UInt8,
        payload: [UInt8]
    ) {
        self.version = version
        self.cmdType = cmdType
        self.encryption = encryption
        self.reserved0 = reserved0
        self.reserved1 = reserved1
        self.reserved2 = reserved2
        self.seq = seq
        self.cmdSet = cmdSet
        self.cmdId = cmdId
        self.payload = payload
    }

    public var isResponse: Bool {
        (cmdType & 0x20) != 0
    }
}

/// Decoding errors for raw DJI R SDK (`0xAA`) frames.
public enum DJIRSDKFrameError: Error, Equatable, Hashable, Sendable {
    case tooShort(actual: Int)
    case invalidSOF(UInt8)
    case lengthMismatch(declared: Int, actual: Int)
    case crc16Mismatch(expected: UInt16, actual: UInt16)
    case crc32Mismatch(expected: UInt32, actual: UInt32)
}

/// Pure encoder and validator for DJI R SDK (`0xAA`) frames.
public enum DJIRSDKCodec {
    /// Serializes `frame` with header CRC-16 (over bytes `0..<10`) and trailing CRC-32
    /// (over bytes `0..<(total - 4)`). Returns `nil` if length exceeds 1023 bytes or version > 63.
    public static func encode(_ frame: DJIRSDKFrame) -> [UInt8]? {
        guard frame.version <= 0x3F else { return nil }
        let totalLength = DJIRSDKHighlightWire.minimumFrameLength + frame.payload.count
        guard totalLength <= DJIRSDKHighlightWire.maximumFrameLength else { return nil }

        let verLen: UInt16 = (UInt16(frame.version) << 10) | UInt16(totalLength & 0x03FF)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(totalLength)
        bytes.append(DJIRSDKHighlightWire.sof)
        bytes.append(UInt8(verLen & 0xFF))
        bytes.append(UInt8((verLen >> 8) & 0xFF))
        bytes.append(frame.cmdType)
        bytes.append(frame.encryption)
        bytes.append(frame.reserved0)
        bytes.append(frame.reserved1)
        bytes.append(frame.reserved2)
        bytes.append(UInt8(frame.seq & 0xFF))
        bytes.append(UInt8((frame.seq >> 8) & 0xFF))

        let headerCRC16 = DJIRSDKCRC.crc16(bytes[0..<10])
        bytes.append(UInt8(headerCRC16 & 0xFF))
        bytes.append(UInt8((headerCRC16 >> 8) & 0xFF))

        bytes.append(frame.cmdSet)
        bytes.append(frame.cmdId)
        bytes.append(contentsOf: frame.payload)

        let bodyCRC32 = DJIRSDKCRC.crc32(bytes[0..<bytes.count])
        bytes.append(UInt8(bodyCRC32 & 0xFF))
        bytes.append(UInt8((bodyCRC32 >> 8) & 0xFF))
        bytes.append(UInt8((bodyCRC32 >> 16) & 0xFF))
        bytes.append(UInt8((bodyCRC32 >> 24) & 0xFF))
        return bytes
    }

    /// Parses and validates an R SDK (`0xAA`) frame including SOF, length, CRC-16, and CRC-32.
    public static func decode(_ bytes: [UInt8]) -> Result<DJIRSDKFrame, DJIRSDKFrameError> {
        guard bytes.count >= DJIRSDKHighlightWire.minimumFrameLength else {
            return .failure(.tooShort(actual: bytes.count))
        }
        guard bytes[0] == DJIRSDKHighlightWire.sof else {
            return .failure(.invalidSOF(bytes[0]))
        }

        let verLen = UInt16(bytes[1]) | (UInt16(bytes[2]) << 8)
        let version = UInt8((verLen >> 10) & 0x3F)
        let declaredLength = Int(verLen & 0x03FF)
        guard declaredLength == bytes.count else {
            return .failure(.lengthMismatch(declared: declaredLength, actual: bytes.count))
        }

        let actualCRC16 = UInt16(bytes[10]) | (UInt16(bytes[11]) << 8)
        let expectedCRC16 = DJIRSDKCRC.crc16(bytes[0..<10])
        guard actualCRC16 == expectedCRC16 else {
            return .failure(.crc16Mismatch(expected: expectedCRC16, actual: actualCRC16))
        }

        let crc32Offset = bytes.count - 4
        let actualCRC32 = UInt32(bytes[crc32Offset])
            | (UInt32(bytes[crc32Offset + 1]) << 8)
            | (UInt32(bytes[crc32Offset + 2]) << 16)
            | (UInt32(bytes[crc32Offset + 3]) << 24)
        let expectedCRC32 = DJIRSDKCRC.crc32(bytes[0..<crc32Offset])
        guard actualCRC32 == expectedCRC32 else {
            return .failure(.crc32Mismatch(expected: expectedCRC32, actual: actualCRC32))
        }

        let payload = Array(bytes[14..<crc32Offset])
        let seq = UInt16(bytes[8]) | (UInt16(bytes[9]) << 8)
        return .success(DJIRSDKFrame(
            version: version,
            cmdType: bytes[3],
            encryption: bytes[4],
            reserved0: bytes[5],
            reserved1: bytes[6],
            reserved2: bytes[7],
            seq: seq,
            cmdSet: bytes[12],
            cmdId: bytes[13],
            payload: payload
        ))
    }
}

// MARK: - Recording-Only Highlight Mirror Safety Gate

/// Shooting mode classification used to ensure R SDK Quick Switch (`0x00/0x11`) is only sent
/// during video-recording modes that support in-clip highlight markers.
public enum DJIRSDKHighlightShootingMode: String, Codable, Equatable, Hashable, Sendable {
    case video
    case slowMotion
    case hyperlapse
    case photo
    case timelapse
    case other

    /// Only active video-capture modes accept in-clip highlight diamonds via short Quick Switch.
    public var isHighlightEligible: Bool {
        switch self {
        case .video, .slowMotion, .hyperlapse: true
        case .photo, .timelapse, .other: false
        }
    }

    /// Maps an R SDK `0x1D/0x02` camera mode byte (`0x00` SlowMo, `0x01` Video, `0x02` Timelapse,
    /// `0x05` Photo, `0x0A` Hyperlapse) into `DJIRSDKHighlightShootingMode`.
    public static func fromRSDKModeByte(_ byte: UInt8) -> Self {
        switch byte {
        case 0x00: .slowMotion
        case 0x01: .video
        case 0x0A: .hyperlapse
        case 0x05: .photo
        case 0x02: .timelapse
        default: .other
        }
    }

    /// Maps OpenCine's `ShootingMode` vocabulary into `DJIRSDKHighlightShootingMode`.
    /// Fails closed on `.photo`, `.livePhoto`, `.timeLapse`, and `.superNight` (only `.video`,
    /// `.slowMo`, and `.hyperLapse` are confirmed highlight-eligible).
    public static func fromOpenCineMode(_ mode: ShootingMode) -> Self {
        switch mode {
        case .video: .video
        case .slowMo: .slowMotion
        case .hyperLapse: .hyperlapse
        case .photo, .livePhoto: .photo
        case .timeLapse: .timelapse
        case .superNight: .other
        }
    }
}

/// Explicit reason why R SDK `0x00/0x11` highlight emission was refused.
///
/// Short Quick Switch switches camera shooting modes when idle, so every non-confirmed-recording
/// state MUST be refused without transmitting wire bytes.
public enum DJIRSDKHighlightRefusalReason: Error, Equatable, Hashable, Sendable {
    case unsupportedModel(String)
    case disconnected
    case recordingStateStopped
    case recordingStateUnknown
    case staleRecordingTelemetry
    case stopPending
    case inPlaybackMode
    case unsupportedShootingMode(DJIRSDKHighlightShootingMode)

    public var description: String {
        switch self {
        case .unsupportedModel(let name):
            "\(name) does not support R SDK 0x00/0x11 highlight mirroring (Action 4 / 5 Pro / 6 only)."
        case .disconnected:
            "Camera link is not connected."
        case .recordingStateStopped:
            "Refused R SDK highlight mirror: camera is stopped (short Quick Switch changes modes when idle)."
        case .recordingStateUnknown:
            "Refused R SDK highlight mirror: recording state is unknown (must be positively confirmed recording)."
        case .staleRecordingTelemetry:
            "Refused R SDK highlight mirror: recording telemetry is missing or stale."
        case .stopPending:
            "Refused R SDK highlight mirror: a stop-recording command is pending."
        case .inPlaybackMode:
            "Refused R SDK highlight mirror: camera is in playback mode."
        case .unsupportedShootingMode(let mode):
            "Refused R SDK highlight mirror: shooting mode '\(mode.rawValue)' does not support video highlights."
        }
    }
}

/// Complete safety snapshot required to authorize a recording-only R SDK `0x00/0x11` highlight frame.
public struct DJIRSDKHighlightSafetyContext: Equatable, Sendable {
    public let model: CameraModel
    public let modelId: Int?
    public let rsdkDeviceId: UInt16?
    public let isConnected: Bool
    public let recordingState: RecordingState
    /// Monotonic instant of the most recent positive `.recording` telemetry confirmation.
    public let lastRecordingTelemetryAt: MonotonicInstant?
    public let now: MonotonicInstant
    public let maxTelemetryAge: Duration
    public let stopPending: Bool
    public let isInPlaybackMode: Bool
    /// Optional shooting mode when reported by telemetry; if present, must be highlight-eligible.
    public let shootingMode: DJIRSDKHighlightShootingMode?

    public init(
        model: CameraModel,
        modelId: Int? = nil,
        rsdkDeviceId: UInt16? = nil,
        isConnected: Bool,
        recordingState: RecordingState,
        lastRecordingTelemetryAt: MonotonicInstant?,
        now: MonotonicInstant,
        maxTelemetryAge: Duration = DJIRSDKHighlightWire.defaultMaxRecordingTelemetryAge,
        stopPending: Bool = false,
        isInPlaybackMode: Bool = false,
        shootingMode: DJIRSDKHighlightShootingMode? = nil
    ) {
        self.model = model
        self.modelId = modelId
        self.rsdkDeviceId = rsdkDeviceId
        self.isConnected = isConnected
        self.recordingState = recordingState
        self.lastRecordingTelemetryAt = lastRecordingTelemetryAt
        self.now = now
        self.maxTelemetryAge = maxTelemetryAge
        self.stopPending = stopPending
        self.isInPlaybackMode = isInPlaybackMode
        self.shootingMode = shootingMode
    }
}

/// Model-capability and recording-freshness safety gate for R SDK `0x00/0x11` highlight mirroring.
public enum DJIRSDKHighlightGate {
    /// BLE model IDs for Action 4 (`0x0014`), Action 5 Pro (`0x0015`), and Action 6 (`0x0018`).
    public static let supportedBLEModelIDs: Set<Int> = [0x0014, 0x0015, 0x0018]
    /// R SDK device IDs for Action 4 (`0xFF33`), Action 5 Pro (`0xFF44`), and Action 6 (`0xFF55`).
    public static let supportedRSDKDeviceIDs: Set<UInt16> = [0xFF33, 0xFF44, 0xFF55]

    private enum SupportedActionGeneration: Equatable {
        case action4
        case action5Pro
        case action6

        init?(bleModelId: Int) {
            switch bleModelId {
            case 0x0014: self = .action4
            case 0x0015: self = .action5Pro
            case 0x0018: self = .action6
            default: return nil
            }
        }

        init?(rsdkDeviceId: UInt16) {
            switch rsdkDeviceId {
            case 0xFF33: self = .action4
            case 0xFF44: self = .action5Pro
            case 0xFF55: self = .action6
            default: return nil
            }
        }
    }

    private enum NameIdentityCheck: Equatable {
        case supported(SupportedActionGeneration)
        case explicitlyUnsupported
        case neutral
    }

    private static func classifyModelName(_ model: CameraModel) -> NameIdentityCheck {
        let normalized = model.name
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")

        // Reject known unsupported families, older Action bodies, and Xtra rebadges explicitly.
        let unsupportedTokens = [
            "pocket", "muse", "nano", "atto", "360", "xtra", "edge",
            "action2", "action3", "mavic", "neo", "drone",
        ]
        if unsupportedTokens.contains(where: { normalized.contains($0) }) {
            return .explicitlyUnsupported
        }
        if normalized.contains("action6") { return .supported(.action6) }
        if normalized.contains("action5") { return .supported(.action5Pro) }
        if normalized.contains("action4") { return .supported(.action4) }
        return .neutral
    }

    /// True ONLY when ALL supplied identity signals (`model`, `modelId`, `rsdkDeviceId`) are
    /// mutually consistent and positively identify genuine Osmo Action 4, Action 5 Pro, or Action 6.
    ///
    /// Rejects conflicting identities (e.g. Pocket 3 `modelId: 0x0020` paired with `rsdkDeviceId: 0xFF55`),
    /// Xtra rebadges (e.g. Xtra Edge Pro sharing `0x0015`), Pocket/Nano/360/Action 2/Action 3, drones,
    /// and unknown models.
    public static func supportsRSDKHighlightMirror(
        model: CameraModel,
        modelId: Int? = nil,
        rsdkDeviceId: UInt16? = nil
    ) -> Bool {
        if model.isDrone { return false }

        let nameCheck = classifyModelName(model)
        if case .explicitlyUnsupported = nameCheck {
            return false
        }

        var resolvedGenerations: [SupportedActionGeneration] = []

        if case .supported(let gen) = nameCheck {
            resolvedGenerations.append(gen)
        }
        if let modelId {
            guard let gen = SupportedActionGeneration(bleModelId: modelId) else {
                return false
            }
            resolvedGenerations.append(gen)
        }
        if let rsdkDeviceId {
            guard let gen = SupportedActionGeneration(rsdkDeviceId: rsdkDeviceId) else {
                return false
            }
            resolvedGenerations.append(gen)
        }

        guard let first = resolvedGenerations.first else {
            return false
        }
        return resolvedGenerations.allSatisfy { $0 == first }
    }

    /// Evaluates every safety precondition before allowing `0x00/0x11` short Quick Switch emission.
    /// Returns `nil` ONLY when ALL safety checks pass; otherwise returns the exact refusal reason.
    public static func refusalReason(for context: DJIRSDKHighlightSafetyContext) -> DJIRSDKHighlightRefusalReason? {
        guard supportsRSDKHighlightMirror(
            model: context.model,
            modelId: context.modelId,
            rsdkDeviceId: context.rsdkDeviceId
        ) else {
            return .unsupportedModel(context.model.name)
        }
        guard context.isConnected else {
            return .disconnected
        }
        guard !context.stopPending else {
            return .stopPending
        }
        guard !context.isInPlaybackMode else {
            return .inPlaybackMode
        }
        switch context.recordingState {
        case .recording:
            break
        case .stopped:
            return .recordingStateStopped
        case .unknown:
            return .recordingStateUnknown
        }
        guard let telemetryAt = context.lastRecordingTelemetryAt,
              context.maxTelemetryAge >= .zero
        else {
            return .staleRecordingTelemetry
        }
        let age = context.now - telemetryAt
        guard age >= .zero, age <= context.maxTelemetryAge else {
            return .staleRecordingTelemetry
        }
        if let mode = context.shootingMode, !mode.isHighlightEligible {
            return .unsupportedShootingMode(mode)
        }
        return nil
    }

    /// Convenience boolean wrapper around `refusalReason(for:)`.
    public static func canEmitHighlight(_ context: DJIRSDKHighlightSafetyContext) -> Bool {
        refusalReason(for: context) == nil
    }

    /// Builds and encodes the `0xAA` R SDK `0x00/0x11` (`02 01 00 00`) highlight mirror frame ONLY
    /// when `context` passes every safety check. Refuses transmission on idle, unknown, stale, or
    /// unsupported cameras.
    public static func buildGatedHighlightWireBytes(
        context: DJIRSDKHighlightSafetyContext,
        seq: UInt16
    ) -> Result<[UInt8], DJIRSDKHighlightRefusalReason> {
        if let reason = refusalReason(for: context) {
            return .failure(reason)
        }
        let frame = DJIRSDKFrame(
            version: 0,
            cmdType: DJIRSDKHighlightWire.cmdTypeNoResponse,
            encryption: 0,
            seq: seq,
            cmdSet: DJIRSDKHighlightWire.cmdSetKeyEvent,
            cmdId: DJIRSDKHighlightWire.cmdIdKeyEvent,
            payload: DJIRSDKHighlightWire.shortQuickSwitchPayload
        )
        // Fixed 22-byte frame is always within 1023-byte limit.
        return .success(DJIRSDKCodec.encode(frame)!)
    }
}

// MARK: - Best-Effort Highlight Mirror Coordinator

/// Narrow write-only R SDK highlight mirror target for one Action camera.
/// Never exposes stop-recording or mode-switching methods.
///
/// `enqueueRSDKHighlightWireBytes` is intentionally **synchronous** on `@MainActor` so there is
/// zero suspension point between verifying fresh recording state and enqueueing the CoreBluetooth
/// `writeValue(_:for:type:.withoutResponse)` packet (preventing TOCTOU mode switches if recording stops).
@MainActor
public protocol DJIRSDKHighlightMirrorTarget: AnyObject {
    var cameraID: UUID { get }
    var nickname: String { get }

    func currentHighlightSafetyContext(now: MonotonicInstant) -> DJIRSDKHighlightSafetyContext
    func nextHighlightSequenceNumber() -> UInt16
    /// Synchronous, non-suspending best-effort BLE enqueue of a freshly gated `0xAA` `0x00/0x11` frame.
    func enqueueRSDKHighlightWireBytes(_ bytes: [UInt8]) throws
}

/// Per-camera outcome of mirroring a StageCam Typed Cue Pad marker into an Action camera.
public struct DJIRSDKHighlightMirrorResult: Identifiable, Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        case sent(seq: UInt16, byteCount: Int)
        case skippedCueType(ShowCueType)
        case refused(DJIRSDKHighlightRefusalReason)
        case transportFailed(String)

        public var didTransmit: Bool {
            if case .sent = self { return true }
            return false
        }
    }

    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let status: Status

    public init(cameraID: UUID, nickname: String, status: Status) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.status = status
    }
}

/// Best-effort R SDK highlight mirror coordinator.
///
/// StageCam's local Typed Cue Pad (`ShowCueMarker`) ALWAYS remains authoritative. Mirroring an
/// in-camera highlight diamond never blocks local cue creation, never throws, and evaluates the
/// recording-only safety gate synchronously immediately before BLE enqueue with zero suspension gap.
@MainActor
public final class DJIRSDKHighlightMirrorCoordinator {
    private let now: @Sendable () -> MonotonicInstant
    public var mirroredCueTypes: Set<ShowCueType>

    public init(
        now: @escaping @Sendable () -> MonotonicInstant = MonotonicInstant.now,
        mirroredCueTypes: Set<ShowCueType> = [.highlight]
    ) {
        self.now = now
        self.mirroredCueTypes = mirroredCueTypes
    }

    /// Synchronously evaluates the safety gate and enqueues `0x00/0x11` frames to eligible Action 4 /
    /// 5 Pro / 6 targets with zero suspension points between state verification and BLE write.
    /// Never fails or modifies `cue`; every refusal or transport error is isolated per camera.
    public func mirrorCue(
        _ cue: ShowCueMarker,
        to targets: [any DJIRSDKHighlightMirrorTarget]
    ) -> [DJIRSDKHighlightMirrorResult] {
        let effectiveType = cue.effectiveCueType
        guard mirroredCueTypes.contains(effectiveType) else {
            return targets.map {
                DJIRSDKHighlightMirrorResult(
                    cameraID: $0.cameraID,
                    nickname: $0.nickname,
                    status: .skippedCueType(effectiveType)
                )
            }
        }

        var results: [DJIRSDKHighlightMirrorResult] = []
        results.reserveCapacity(targets.count)
        for target in targets {
            let context = target.currentHighlightSafetyContext(now: now())
            let seq = target.nextHighlightSequenceNumber()
            switch DJIRSDKHighlightGate.buildGatedHighlightWireBytes(context: context, seq: seq) {
            case .failure(let reason):
                results.append(DJIRSDKHighlightMirrorResult(
                    cameraID: target.cameraID,
                    nickname: target.nickname,
                    status: .refused(reason)
                ))
            case .success(let wireBytes):
                do {
                    try target.enqueueRSDKHighlightWireBytes(wireBytes)
                    results.append(DJIRSDKHighlightMirrorResult(
                        cameraID: target.cameraID,
                        nickname: target.nickname,
                        status: .sent(seq: seq, byteCount: wireBytes.count)
                    ))
                } catch {
                    results.append(DJIRSDKHighlightMirrorResult(
                        cameraID: target.cameraID,
                        nickname: target.nickname,
                        status: .transportFailed(error.localizedDescription)
                    ))
                }
            }
        }
        return results
    }
}

// MARK: - DUML 0x02/0xFF Highlight Readback (PullHighLightAction)

/// One embedded in-camera highlight timestamp read back from a clip via DUML `0x02/0xFF`.
public struct DJIClipHighlightMark: Codable, Equatable, Hashable, Sendable {
    public let startTimeMilliseconds: UInt32

    public init(startTimeMilliseconds: UInt32) {
        self.startTimeMilliseconds = startTimeMilliseconds
    }

    public var startTimeSeconds: Double {
        Double(startTimeMilliseconds) / 1000.0
    }
}

/// Decoded embedded highlight list for one media clip handle (`0x02/0xFF` `PullHighLightAction`).
public struct DJIClipHighlights: Codable, Equatable, Hashable, Sendable {
    public let handle: UInt32
    public let declaredLength: UInt32
    public let marks: [DJIClipHighlightMark]

    public init(handle: UInt32, declaredLength: UInt32, marks: [DJIClipHighlightMark]) {
        self.handle = handle
        self.declaredLength = declaredLength
        self.marks = marks
    }

    /// Converts embedded camera highlight marks into StageCam `ShowCueMarker` items tagged
    /// `.highlight` for non-destructive display or import alongside local authoritative cues.
    public func toShowCueMarkers(
        clipStartedAtUTC: Date,
        cameraNickname: String? = nil
    ) -> [ShowCueMarker] {
        marks.enumerated().map { index, mark in
            let elapsed = mark.startTimeSeconds
            let prefix = cameraNickname.map { "\($0) Highlight" } ?? "Camera Highlight"
            return ShowCueMarker.makeTyped(
                type: .highlight,
                timestampUTC: clipStartedAtUTC.addingTimeInterval(elapsed),
                elapsedSeconds: elapsed,
                label: "\(prefix) \(index + 1)",
                note: "Imported from camera highlight (\(mark.startTimeMilliseconds) ms)"
            )
        }
    }
}

/// Decoded outcome of a DUML `0x02/0xFF` (`PullHighLightAction`) readback reply.
public enum DJIHighlightReadbackResult: Equatable, Hashable, Sendable {
    case highlights(DJIClipHighlights)
    case unsupportedByFirmware
    case rejected(code: UInt8, reason: String)
    case handleMismatch(expected: UInt32, actual: UInt32)
    case malformed(String)
    case unmatched
}

/// Pure DUML codec for `0x02/0xFF` (`PullHighLightAction`) embedded clip highlight readback.
public enum DJIHighlightReadbackCodec {
    /// Encodes a DUML `0x02/0xFF` `PullHighLightAction` request:
    /// sender `0x02`, receiver `0x01`, flags `0x40`,
    /// payload `40 2F 00 01 0B 00 00 00 <handle: u32-LE> 00 00`.
    public static func encodePullHighlightsRequest(handle: UInt32, seq: UInt16 = 0) -> Duml.Frame {
        var payload: [UInt8] = []
        payload.reserveCapacity(14)
        payload.append(contentsOf: DJIRSDKHighlightWire.pullHighlightHeader)
        payload.append(contentsOf: DJIRSDKHighlightWire.pullHighlightRequestLengthBytes)
        payload.append(UInt8(handle & 0xFF))
        payload.append(UInt8((handle >> 8) & 0xFF))
        payload.append(UInt8((handle >> 16) & 0xFF))
        payload.append(UInt8((handle >> 24) & 0xFF))
        payload.append(0x00)
        payload.append(0x00)
        return Duml.Frame(
            sender: Duml.senderApp,
            receiver: Duml.rxCamera,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: DJIRSDKHighlightWire.pullHighlightCmdSet,
            cmdId: DJIRSDKHighlightWire.pullHighlightCmdId,
            payload: payload
        )
    }

    /// Serializes a `0x02/0xFF` request frame to DUML wire bytes (`0x55` SOF + CRCs).
    public static func encodePullHighlightsWireBytes(handle: UInt32, seq: UInt16 = 0) -> [UInt8] {
        Duml.encode(encodePullHighlightsRequest(handle: handle, seq: seq))
    }

    /// Decodes a `0x02/0xFF` DUML reply frame from camera (`0x01`) addressed to app (`0x02`).
    public static func decodePullHighlightsReply(
        _ frame: Duml.Frame,
        expectedHandle: UInt32? = nil,
        expectedSeq: UInt16? = nil
    ) -> DJIHighlightReadbackResult {
        guard frame.sender == Duml.rxCamera,
              frame.receiver == Duml.senderApp,
              Duml.isCommandReply(frame.flags),
              frame.cmdSet == DJIRSDKHighlightWire.pullHighlightCmdSet,
              frame.cmdId == DJIRSDKHighlightWire.pullHighlightCmdId
        else {
            return .unmatched
        }
        if let expectedSeq, frame.seq != expectedSeq {
            return .unmatched
        }
        return decodePullHighlightsPayload(frame.payload, expectedHandle: expectedHandle)
    }

    /// Decodes a `0x02/0xFF` reply payload:
    /// `00 40 2F 00 01 <len: u32-LE> <handle: u32-LE> <count: u8> 00 { 00 <startTimeMs: u32-LE> } × count`
    /// (`count` at byte 13, first `startTimeMs` at byte 16, stride 5).
    public static func decodePullHighlightsPayload(
        _ payload: [UInt8],
        expectedHandle: UInt32? = nil
    ) -> DJIHighlightReadbackResult {
        guard let status = payload.first else {
            return .malformed("Empty 0x02/0xFF PullHighLightAction reply payload.")
        }
        if status != 0x00 {
            let parsed = CameraReply.parse(payload)
            if case .unsupported = parsed {
                return .unsupportedByFirmware
            }
            return .rejected(code: status, reason: parsed.message)
        }
        guard payload.count >= DJIRSDKHighlightWire.pullHighlightReplyHeaderLength else {
            return .malformed("Truncated 0x02/0xFF reply header (\(payload.count) bytes).")
        }
        guard Array(payload[1...4]) == DJIRSDKHighlightWire.pullHighlightHeader else {
            return .malformed("Unexpected 0x02/0xFF expansion signature (expected 40 2F 00 01).")
        }

        let declaredLength = readUInt32LE(payload, offset: 5)
        let handle = readUInt32LE(payload, offset: 9)
        if let expectedHandle, handle != expectedHandle {
            return .handleMismatch(expected: expectedHandle, actual: handle)
        }

        let count = Int(payload[DJIRSDKHighlightWire.pullHighlightCountOffset])
        let requiredBytes = DJIRSDKHighlightWire.pullHighlightReplyHeaderLength
            + count * DJIRSDKHighlightWire.pullHighlightMarkStride
        guard payload.count >= requiredBytes else {
            return .malformed(
                "Truncated 0x02/0xFF highlight list: declared \(count) marks requiring \(requiredBytes) bytes, received \(payload.count)."
            )
        }

        let minimumDeclaredBodyLength = DJIRSDKHighlightWire.pullHighlightMinimumBodyPrefixLength
            + count * DJIRSDKHighlightWire.pullHighlightMarkStride
        guard UInt64(declaredLength) >= UInt64(minimumDeclaredBodyLength),
              UInt64(declaredLength) <= UInt64(payload.count)
        else {
            return .malformed(
                "Inconsistent 0x02/0xFF declared length \(declaredLength) for \(count) marks in \(payload.count)-byte payload."
            )
        }

        var marks: [DJIClipHighlightMark] = []
        marks.reserveCapacity(count)
        for index in 0..<count {
            let msOffset = DJIRSDKHighlightWire.pullHighlightFirstMarkOffset
                + index * DJIRSDKHighlightWire.pullHighlightMarkStride
            let ms = readUInt32LE(payload, offset: msOffset)
            marks.append(DJIClipHighlightMark(startTimeMilliseconds: ms))
        }

        return .highlights(DJIClipHighlights(
            handle: handle,
            declaredLength: declaredLength,
            marks: marks
        ))
    }

    private static func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}

// MARK: - Media Offload Highlight Readback Client (Idle-Only)

/// Idle-only DUML `0x02/0xFF` readback client for pulling embedded clip highlights from a
/// `DJIStationSession` during media offload. Strictly refuses queries unless confirmed `.stopped`.
@MainActor
public final class DJIStationHighlightReadbackClient {
    private weak var session: DJIStationSession?
    private let timeout: Duration

    public init(session: DJIStationSession, timeout: Duration = .seconds(2)) {
        self.session = session
        self.timeout = timeout
    }

    public func pullHighlights(handle: UInt32) async -> DJIHighlightReadbackResult {
        guard !Task.isCancelled,
              let session,
              session.linkStatus.isConnected,
              session.telemetry.recording.isConfirmedStopped,
              !session.isCommandInFlight,
              !session.isTestingCapabilities
        else {
            return .unmatched
        }
        let request = DJIHighlightReadbackCodec.encodePullHighlightsRequest(handle: handle, seq: 0)
        do {
            let reply = try await session.requestMediaPlaybackFrame(request, timeout: timeout)
            return DJIHighlightReadbackCodec.decodePullHighlightsReply(
                reply,
                expectedHandle: handle,
                expectedSeq: nil
            )
        } catch {
            return .unmatched
        }
    }
}
