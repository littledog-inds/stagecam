import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Onboard DJI Osmo Action 6 (`0x0018`) Voice Control state (`0x02/0x8E` PID `0x000A`).
///
/// Separate from Auditorium Stealth (LEDs/beeps): disabling Voice Control prevents loud stage
/// or crowd speech ("Stop Recording" / "Shut Down") from halting or powering off the camera
/// mid-take.
public enum DJIVoiceControlState: String, CaseIterable, Codable, Hashable, Sendable {
    /// Voice Control disabled (`0x00`) — safe for live show recording.
    case off
    /// Voice Control enabled (`0x01`) — camera listens for "Stop Recording" / "Shut Down".
    case on

    public var wireByte: UInt8 {
        switch self {
        case .off: 0x00
        case .on: 0x01
        }
    }

    public init?(wireByte: UInt8) {
        switch wireByte {
        case 0x00: self = .off
        case 0x01: self = .on
        default: return nil
        }
    }

    public var label: String {
        switch self {
        case .off: "Off (Safe)"
        case .on: "On (Risk)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .off: "Off"
        case .on: "On"
        }
    }

    public var isSafeForShow: Bool {
        self == .off
    }
}

/// Model-gated Action 6 (`0x0018`) Voice Control pre-show safety capability.
///
/// Strictly gated to DJI Osmo Action 6 (`0x0018`) only; never transmits PID `0x000A` to
/// Pocket 4 Pro (`0x0022`), Pocket 3 (`0x0020`), Osmo Nano (`0x0019`), Action 5 Pro (`0x0015`),
/// drones, or unverified models.
public struct DJIVoiceControlCapability: Equatable, Hashable, Sendable {
    public let modelName: String
    public let isSupported: Bool
    public let statusExplanation: String
    public let onboardGuidance: String

    public init(
        modelName: String,
        isSupported: Bool,
        statusExplanation: String,
        onboardGuidance: String
    ) {
        self.modelName = modelName
        self.isSupported = isSupported
        self.statusExplanation = statusExplanation
        self.onboardGuidance = onboardGuidance
    }

    /// Resolves Action 6 Voice Control kill-switch support strictly for Osmo Action 6 (`0x0018`).
    /// Requires an explicit `0x0018` model ID so unverified/manual-IP cameras without a verified
    /// hardware model ID never receive PID `0x000A` wire traffic.
    public static func make(
        for model: CameraModel,
        modelId: Int? = nil
    ) -> DJIVoiceControlCapability {
        let isAction6Body = !model.isDrone
            && modelId == DJIVoiceControlWireCodec.action6ModelID
            && model.isAction6
            && model.name == "Osmo Action 6"
            && model.datalinkPort == 9004

        if isAction6Body {
            return DJIVoiceControlCapability(
                modelName: model.name,
                isSupported: true,
                statusExplanation: "Wire-confirmed Action 6 (0x0018) pre-show safety kill-switch prevents 'Stop Recording' or 'Shut Down' voice triggers while stopped.",
                onboardGuidance: "On camera: Swipe down → Settings → Voice Control → Off."
            )
        }
        return DJIVoiceControlCapability(
            modelName: model.name,
            isSupported: false,
            statusExplanation: "\(model.name) does not support the Action 6 (0x0018) Voice Control kill-switch.",
            onboardGuidance: "Disable Voice Control directly in camera Settings if supported by this body."
        )
    }
}

/// Strict classification of a `0x02/0x8E` GET reply for PID `0x000A`.
public enum DJIVoiceControlGetReply: Equatable, Hashable, Sendable {
    /// Verified 7-byte GET reply (`00 00 01 0A 00 01 <00|01>`).
    case state(DJIVoiceControlState)
    /// Camera returned `0xE0` (command unsupported by firmware).
    case unsupportedByFirmware
    /// Camera explicitly refused with a non-zero DUML status code (`0xD9`, `0xDF`, `0xE3`, etc.).
    case rejected(code: UInt8, reason: String)
    /// Matched reply frame had an invalid length, wrong PID, invalid value byte, or corrupt body.
    case malformed(String)
    /// Frame did not match `0x02/0x8E`, reply flags (`0xC0`/`0x80`), or expected sequence.
    case unmatched
}

/// Pure DUML wire encoder and strict ACK/GET reply decoder for Action 6 Voice Control
/// (`cmdSet = 0x02`, `cmdId = 0x8E`, PID `0x000A`).
///
/// Wire contract (wire-confirmed on Action 6 `0x0018`, `OpenPocketCine` + 2026-12-22 capture):
/// - GET PID `0x000A`: `00 01 0A 00` -> `00 00 01 0A 00 01 <00|01>` (`00` = Off, `01` = On)
/// - SET PID `0x000A` Off: `01 01 0A 00 01 00` -> strict 1-byte ACK `[0x00]`
public enum DJIVoiceControlWireCodec {
    public static let action6ModelID: Int = 0x0018
    public static let cmdSet: UInt8 = 0x02
    public static let cmdId: UInt8 = 0x8E
    public static let pid: UInt16 = 0x000A

    /// Keyed `0x02/0x8E` SET command disabling Action 6 Voice Control (`01 01 0A 00 01 00`).
    public static let disableCommand: DJIStealthWireCommand = .param8E(
        pid: pid,
        value: [DJIVoiceControlState.off.wireByte]
    )

    /// Encodes the read-only `0x02/0x8E` GET request (`00 01 0A 00`) for PID `0x000A`.
    public static func encodeGetFrame(seq: UInt16 = 0) -> Duml.Frame {
        DJIStealthWireCodec.encodeGetFrame(pid: pid, seq: seq)
    }

    /// Encodes the `0x02/0x8E` SET Off request (`01 01 0A 00 01 00`) for PID `0x000A`.
    public static func encodeDisableFrame(seq: UInt16 = 0) -> Duml.Frame {
        Duml.Frame(
            sender: Duml.senderApp,
            receiver: Duml.rxCamera,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: cmdSet,
            cmdId: cmdId,
            payload: [
                0x01, 0x01,
                UInt8(pid & 0xFF),
                UInt8((pid >> 8) & 0xFF),
                0x01,
                DJIVoiceControlState.off.wireByte,
            ]
        )
    }

    /// Serializes a DUML frame including SOF (`0x55`), CRC-8 header, and trailing CRC-16.
    public static func encodeWireBytes(_ frame: Duml.Frame) -> [UInt8] {
        Duml.encode(frame)
    }

    /// Strictly verifies a `0x02/0x8E` SET ACK reply frame using `DJIStealthWireCodec` single-byte
    /// ACK rules (accepts only `[0x00]` from camera `0x01` to app `0x02`; rejects `0xD9`/`0xDF`/`0xE0`/`0xE3` or wrong length).
    public static func decodeSetAckReply(
        _ frame: Duml.Frame,
        expectedSeq: UInt16
    ) -> DJIStealthAckResult {
        guard frame.sender == Duml.rxCamera,
              frame.receiver == Duml.senderApp
        else {
            return .unmatched
        }
        return DJIStealthWireCodec.decodeAckReply(
            frame,
            expectedCommand: disableCommand,
            expectedSeq: expectedSeq
        )
    }

    /// Strictly verifies a `0x02/0x8E` SET ACK payload (must be a lone status byte).
    public static func decodeSetAckPayload(_ payload: [UInt8]) -> DJIStealthAckResult {
        DJIStealthWireCodec.decodeAckPayload(payload, requireSingleByte: true)
    }

    /// Strictly verifies a `0x02/0x8E` GET reply frame for PID `0x000A`.
    public static func decodeGetReply(
        _ frame: Duml.Frame,
        expectedSeq: UInt16
    ) -> DJIVoiceControlGetReply {
        guard frame.sender == Duml.rxCamera,
              frame.receiver == Duml.senderApp,
              Duml.isCommandReply(frame.flags),
              frame.cmdSet == cmdSet,
              frame.cmdId == cmdId,
              frame.seq == expectedSeq
        else {
            return .unmatched
        }
        return decodeGetPayload(frame.payload)
    }

    /// Strictly verifies a `0x02/0x8E` GET reply payload (`00 00 01 0A 00 01 <00|01>`).
    public static func decodeGetPayload(_ payload: [UInt8]) -> DJIVoiceControlGetReply {
        guard let status = payload.first else {
            return .malformed("Camera sent an empty Voice Control GET reply.")
        }

        // Non-zero single-byte DUML error replies (e.g. 0xD9, 0xDF, 0xE0, 0xE3).
        if payload.count == 1 {
            if status == 0x00 {
                return .malformed("Expected 7-byte Voice Control GET reply, received 1-byte 0x00.")
            }
            let parsed = CameraReply.parse(payload)
            switch parsed {
            case .unsupported:
                return .unsupportedByFirmware
            case .wrongState, .badParameter, .other, .ok:
                return .rejected(code: status, reason: parsed.message)
            }
        }

        // Valid GET reply is strictly 7 bytes: `00 00 01 0A 00 01 <00|01>`.
        guard payload.count == 7 else {
            return .malformed("Expected 7-byte Voice Control GET reply, received \(payload.count) bytes.")
        }
        guard payload[0] == 0x00,
              payload[1] == 0x00,
              payload[2] == 0x01,
              payload[5] == 0x01
        else {
            return .malformed("Voice Control GET reply header did not match 00 00 01 <pid> 01.")
        }

        let replyPID = UInt16(payload[3]) | (UInt16(payload[4]) << 8)
        guard replyPID == pid else {
            return .malformed(
                String(format: "Voice Control GET reply PID 0x%04X did not match expected 0x%04X.", replyPID, pid)
            )
        }

        guard let state = DJIVoiceControlState(wireByte: payload[6]) else {
            return .malformed(
                String(format: "Voice Control GET reply carried invalid state byte 0x%02X.", payload[6])
            )
        }
        return .state(state)
    }
}

/// Outcome of an Action 6 Voice Control pre-show safety disable or status query.
public enum DJIVoiceControlOutcome: Equatable, Hashable, Sendable {
    /// SET PID `0x000A = 00` returned strict `[0x00]` ACK AND GET readback confirmed `00` (Off).
    case confirmedOff
    /// Read-only GET PID `0x000A` succeeded and reported `.off` or `.on`.
    case readState(DJIVoiceControlState)
    /// SET returned `[0x00]` ACK, but GET readback did not confirm Off (reported `.on`).
    case readbackMismatch(reported: DJIVoiceControlState)
    /// SET returned `[0x00]` ACK, but the mandatory GET readback failed, timed out, or was aborted.
    case readbackFailed(String)
    /// Camera is not Osmo Action 6 (`0x0018`) or firmware explicitly returned `0xE0`.
    case unsupported(String)
    /// Refused because camera is currently recording.
    case skippedRecording(String)
    /// Refused because camera recording state is `.unknown`.
    case skippedRecordingStateUnknown(String)
    /// Refused because camera is offline or datalink is unhealthy.
    case skippedDisconnected(String)
    /// Refused because another command or capability test is in flight.
    case skippedBusy(String)
    /// Camera explicitly refused with a non-zero DUML status byte (`0xD9`, `0xDF`, `0xE3`, etc.).
    case refused(code: UInt8, reason: String)
    /// Matched reply payload was empty or structurally invalid.
    case malformedReply(String)
    /// Camera did not reply before timeout.
    case timedOut
    /// Frame could not be transmitted or connection generation changed mid-flight.
    case notSent(String)

    public var isConfirmedOff: Bool {
        switch self {
        case .confirmedOff, .readState(.off):
            return true
        default:
            return false
        }
    }

    public var isUnsupported: Bool {
        if case .unsupported = self { return true }
        return false
    }

    public var userMessage: String? {
        switch self {
        case .confirmedOff, .readState:
            return nil
        case .readbackMismatch(let reported):
            return "Voice Control readback reported \(reported.label) after SET Off; verify on camera."
        case .readbackFailed(let msg),
             .unsupported(let msg),
             .skippedRecording(let msg),
             .skippedRecordingStateUnknown(let msg),
             .skippedDisconnected(let msg),
             .skippedBusy(let msg),
             .malformedReply(let msg),
             .notSent(let msg):
            return msg
        case .refused(let code, let reason):
            return String(format: "Camera refused Voice Control command (0x%02X: %@).", code, reason)
        case .timedOut:
            return "Camera did not acknowledge the Voice Control command in time."
        }
    }
}

/// Per-camera outcome for batch Action 6 Voice Control pre-show disable.
public struct DJIVoiceControlCameraResult: Identifiable, Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        case confirmedOff
        case readbackMismatch(reported: DJIVoiceControlState)
        case unsupported(String)
        case skippedRecording
        case skippedRecordingStateUnknown
        case skippedDisconnected
        case skippedBusy
        case failed(String)

        public var isConfirmedOff: Bool {
            self == .confirmedOff
        }

        public var shortDescription: String {
            switch self {
            case .confirmedOff:
                return "Voice Control verified Off"
            case .readbackMismatch(let reported):
                return "readback mismatch (\(reported.label))"
            case .unsupported:
                return "unsupported"
            case .skippedRecording:
                return "skipped (recording)"
            case .skippedRecordingStateUnknown:
                return "skipped (state unknown)"
            case .skippedDisconnected:
                return "skipped (offline)"
            case .skippedBusy:
                return "skipped (busy)"
            case .failed(let reason):
                return "failed (\(reason))"
            }
        }
    }

    public var id: UUID { cameraID }
    public let cameraID: UUID
    public let nickname: String
    public let modelName: String
    public let status: Status

    public init(
        cameraID: UUID,
        nickname: String,
        modelName: String,
        status: Status
    ) {
        self.cameraID = cameraID
        self.nickname = nickname
        self.modelName = modelName
        self.status = status
    }
}

/// Aggregated result of running pre-show Action 6 Voice Control disable across Action 6 cameras.
public struct DJIVoiceControlBatchSummary: Equatable, Hashable, Sendable {
    public let results: [DJIVoiceControlCameraResult]

    public init(results: [DJIVoiceControlCameraResult]) {
        self.results = results
    }

    public var confirmedOffCount: Int {
        results.filter(\.status.isConfirmedOff).count
    }

    public var mismatchCount: Int {
        results.filter {
            if case .readbackMismatch = $0.status { return true }
            return false
        }.count
    }

    public var skippedRecordingCount: Int {
        results.filter {
            $0.status == .skippedRecording || $0.status == .skippedRecordingStateUnknown
        }.count
    }

    public var skippedOtherCount: Int {
        results.filter {
            $0.status == .skippedDisconnected || $0.status == .skippedBusy
        }.count
    }

    public var failedCount: Int {
        results.filter {
            switch $0.status {
            case .failed, .unsupported: return true
            default: return false
            }
        }.count
    }

    public var isFullSuccess: Bool {
        !results.isEmpty && results.allSatisfy(\.status.isConfirmedOff)
    }

    public var summaryText: String {
        guard !results.isEmpty else {
            return "Action 6 Voice Control: no Action 6 cameras in show kit."
        }
        var parts: [String] = []
        if confirmedOffCount > 0 {
            parts.append("\(confirmedOffCount) verified Off")
        }
        if mismatchCount > 0 {
            parts.append("\(mismatchCount) readback mismatch")
        }
        if skippedRecordingCount > 0 {
            parts.append("\(skippedRecordingCount) recording/unknown skipped")
        }
        if skippedOtherCount > 0 {
            parts.append("\(skippedOtherCount) offline/busy")
        }
        if failedCount > 0 {
            parts.append("\(failedCount) failed")
        }
        return "Action 6 Voice Control: \(parts.joined(separator: ", "))."
    }

    public var detailText: String? {
        let noteworthy = results.filter { !$0.status.isConfirmedOff }
        guard !noteworthy.isEmpty else { return nil }
        return noteworthy
            .map { "\($0.nickname): \($0.status.shortDescription)" }
            .joined(separator: " · ")
    }
}
