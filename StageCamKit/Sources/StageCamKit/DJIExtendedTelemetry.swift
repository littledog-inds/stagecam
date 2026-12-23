import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

// MARK: - Read-only Action 6 0x02/0x8E parameter catalog

/// Read-only DJI `0x02/0x8E` extended telemetry parameter IDs (wire-confirmed on Osmo Action 6
/// 2026-12-22 capture and cross-checked against `OpenPocketCine` and `RB14/dji-vcam`).
public enum DJIExtendedCameraParam: UInt16, CaseIterable, Hashable, Sendable {
    /// Electronic Image Stabilization mode (`1 B`).
    case eis = 0x0008
    /// Voice Control enable (`1 B`: `00` Off, `01` On).
    case voiceControl = 0x000A
    /// Voice Control language (`1 B`: `00` Chinese, `01` English).
    case voiceLanguage = 0x000E
    /// Loop recording duration (`4 B`: `<seconds:u16-LE>` + 2 unresolved upper bytes — strictly READ-ONLY).
    case loopDuration = 0x0018
    /// Auto exposure maximum shutter speed (`1 B`: `00` fps-dependent, `01..05` = 1/100..1/1600).
    case autoShutterMax = 0x0034
    /// Auto aperture f-number bounds (`7 B`: `@3` min u16-LE, `@5` max u16-LE, hundredths of f-number).
    case autoApertureRange = 0x004D

    /// All extended telemetry PIDs in this catalog are strictly read-only here; in particular,
    /// `0x0018` (`loopDuration`) MUST NOT be written via SET because its upper 2 bytes are unresolved.
    public var isRemoteSetForbidden: Bool {
        true
    }

    public var setForbiddenReason: String {
        switch self {
        case .loopDuration:
            "0x02/0x8E PID 0x0018 (loop duration) is strictly read-only because the upper 2 bytes of its 4-byte payload are unresolved."
        default:
            String(
                format: "0x02/0x8E PID 0x%04X is decoded as read-only telemetry in DJIExtendedTelemetry.",
                rawValue
            )
        }
    }

    /// Builds a read-only `0x02/0x8E` GET frame (`00 01 <pid:u16-LE>`).
    public func makeGetFrame(seq: UInt16 = 0) -> Duml.Frame {
        Duml.Frame(
            sender: Duml.senderApp,
            receiver: Duml.rxCamera,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: 0x02,
            cmdId: 0x8E,
            payload: [0x00, 0x01, UInt8(rawValue & 0xFF), UInt8((rawValue >> 8) & 0xFF)]
        )
    }
}

// MARK: - Action 6 0x02/0x8E telemetry types

/// Action 6 Electronic Image Stabilization mode (`0x02/0x8E` PID `0x0008`).
public enum DJIStabilizationMode: UInt8, CaseIterable, Hashable, Sendable {
    case off = 0x00
    case rockSteady = 0x01
    case horizonSteady = 0x02
    case rockSteadyPlus = 0x03
    case horizonBalancing = 0x04

    public var label: String {
        switch self {
        case .off: "Off"
        case .rockSteady: "RockSteady"
        case .horizonSteady: "HorizonSteady"
        case .rockSteadyPlus: "RockSteady+"
        case .horizonBalancing: "HorizonBalancing"
        }
    }
}

// `DJIVoiceControlState` is canonically defined in `DJIVoiceControlSafety.swift` (`wireByte: UInt8`).

/// Action 6 Voice Control recognition language (`0x02/0x8E` PID `0x000E`).
public enum DJIVoiceControlLanguage: UInt8, CaseIterable, Hashable, Sendable {
    case chinese = 0x00
    case english = 0x01

    public var label: String {
        switch self {
        case .chinese: "Chinese"
        case .english: "English"
        }
    }
}

/// Action 6 Loop Recording duration (`0x02/0x8E` PID `0x0018`, strictly READ-ONLY).
public enum DJILoopRecordingDuration: UInt16, CaseIterable, Hashable, Sendable {
    case off = 0
    case minutes5 = 300
    case minutes20 = 1200
    case minutes60 = 3600
    case max = 65535

    /// SET writes for `0x0018` are explicitly forbidden until the upper 2 payload bytes are resolved.
    public static let isRemoteSetForbidden = true
    public static let remoteSetForbiddenReason =
        "Loop duration (0x02/0x8E PID 0x0018) is strictly read-only; upper 2 bytes of its 4-byte wire value are unresolved."

    public var label: String {
        switch self {
        case .off: "Off"
        case .minutes5: "5 min"
        case .minutes20: "20 min"
        case .minutes60: "60 min"
        case .max: "Max"
        }
    }
}

/// Full read-only `0x02/0x8E` PID `0x0018` reading retaining the unresolved upper 2 bytes for
/// diagnostics without permitting SET mutation.
public struct DJILoopRecordingReading: Equatable, Hashable, Sendable {
    public let duration: DJILoopRecordingDuration
    public let rawSeconds: UInt16
    /// Unresolved upper 2 bytes (`value[2]`, `value[3]`) observed in the 4-byte `0x0018` reply.
    public let unresolvedUpperBytes: [UInt8]

    public init(duration: DJILoopRecordingDuration, unresolvedUpperBytes: [UInt8]) {
        self.duration = duration
        self.rawSeconds = duration.rawValue
        self.unresolvedUpperBytes = unresolvedUpperBytes
    }
}

/// Action 6 Auto Exposure maximum shutter ceiling (`0x02/0x8E` PID `0x0034`).
public enum DJIAutoShutterMax: UInt8, CaseIterable, Hashable, Sendable {
    case fpsDependent = 0x00
    case oneOver100 = 0x01
    case oneOver200 = 0x02
    case oneOver400 = 0x03
    case oneOver800 = 0x04
    case oneOver1600 = 0x05

    /// Reciprocal shutter denominator when fixed (`100...1600`), or `nil` when fps-dependent.
    public var denominator: Int? {
        switch self {
        case .fpsDependent: nil
        case .oneOver100: 100
        case .oneOver200: 200
        case .oneOver400: 400
        case .oneOver800: 800
        case .oneOver1600: 1600
        }
    }

    public var label: String {
        switch self {
        case .fpsDependent: "Auto (FPS)"
        case .oneOver100: "1/100"
        case .oneOver200: "1/200"
        case .oneOver400: "1/400"
        case .oneOver800: "1/800"
        case .oneOver1600: "1/1600"
        }
    }
}

/// Action 6 Auto Aperture f-number range (`0x02/0x8E` PID `0x004D` and `0x00/0x99`
/// `cam_auto_aperture_range`, 7-byte value: `@3` min u16-LE, `@5` max u16-LE in hundredths of f-number).
public struct DJIAutoApertureRange: Equatable, Hashable, Sendable {
    public static let subscribeKey = "cam_auto_aperture_range"
    public static let valueByteCount = 7
    /// Plausible f-number bounds in hundredths (`f/1.0` to `f/22.0`), matching OpenCine `irisHundredths`.
    public static let validHundredthsRange = 100...2_200

    public let minHundredths: Int
    public let maxHundredths: Int

    public init?(minHundredths: Int, maxHundredths: Int) {
        guard Self.validHundredthsRange.contains(minHundredths),
              Self.validHundredthsRange.contains(maxHundredths),
              minHundredths <= maxHundredths
        else { return nil }
        self.minHundredths = minHundredths
        self.maxHundredths = maxHundredths
    }

    public var minFNumber: Double { Double(minHundredths) / 100.0 }
    public var maxFNumber: Double { Double(maxHundredths) / 100.0 }

    /// Locale-independent f-number range label (e.g. `"f/2.0–f/4.0"`).
    public var label: String {
        let minLabel = Self.formatFNumber(hundredths: minHundredths)
        if minHundredths == maxHundredths {
            return minLabel
        }
        return "\(minLabel)–\(Self.formatFNumber(hundredths: maxHundredths))"
    }

    private static func formatFNumber(hundredths: Int) -> String {
        String(
            format: "f/%.1f",
            locale: Locale(identifier: "en_US_POSIX"),
            Double(hundredths) / 100.0
        )
    }
}

// MARK: - DJI R SDK 1D/02 thermal state

/// DJI R SDK `1D/02` status push thermal state decoded from payload offset `@30`.
public enum DJIRSDKThermalState: UInt8, CaseIterable, Hashable, Sendable {
    /// `0x00`: Normal operating temperature.
    case normal = 0x00
    /// `0x01`: Thermal warning — recording is still possible.
    case warning = 0x01
    /// `0x02`: Too hot to record.
    case tooHotToRecord = 0x02
    /// `0x03`: Overheating / shutting down.
    case shuttingDown = 0x03

    public static let cmdSet: UInt8 = 0x1D
    public static let cmdId: UInt8 = 0x02
    public static let payloadOffset: Int = 30

    public var label: String {
        switch self {
        case .normal: "Normal"
        case .warning: "Thermal Warning"
        case .tooHotToRecord: "Too Hot to Record"
        case .shuttingDown: "Overheating — Shutting Down"
        }
    }

    /// `true` when the camera can still record (`.normal` and `.warning`).
    public var canRecord: Bool {
        switch self {
        case .normal, .warning: true
        case .tooHotToRecord, .shuttingDown: false
        }
    }

    /// `true` when operators should see a thermal alert badge.
    public var isAlert: Bool {
        self != .normal
    }
}

// MARK: - Read-only extended telemetry decoders

/// Pure, read-only decoders for `timecode_info`, Action 6 `0x02/0x8E` GET replies,
/// `cam_auto_aperture_range`, and DJI R SDK `1D/02 @30` thermal status pushes.
public enum DJIExtendedTelemetryDecoder {
    public static let timecodeSubscribeKey = "timecode_info"

    /// Decodes `timecode_info` (`0x00/0x99`, 8 B: `@3` HH, `@4` MM, `@5` SS, `@6` FF, binary).
    /// Read-only; rejects truncated payloads or out-of-range components (`HH > 23`, `MM/SS > 59`,
    /// `FF > 239`).
    public static func decodeTimecodeInfo(_ value: [UInt8]) -> CameraTimecode? {
        guard value.count >= 8 else { return nil }
        let hours = Int(value[3])
        let minutes = Int(value[4])
        let seconds = Int(value[5])
        let frames = Int(value[6])
        guard (0...23).contains(hours),
              (0...59).contains(minutes),
              (0...59).contains(seconds),
              (0...239).contains(frames)
        else { return nil }
        return CameraTimecode(hours: hours, minutes: minutes, seconds: seconds, frames: frames)
    }

    /// Formats a `CameraTimecode` as zero-padded `HH:MM:SS:FF`.
    public static func formatTimecode(_ timecode: CameraTimecode) -> String {
        String(
            format: "%02d:%02d:%02d:%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            timecode.hours,
            timecode.minutes,
            timecode.seconds,
            timecode.frames
        )
    }

    /// Decodes `0x02/0x8E` PID `0x0008` EIS mode from a GET reply payload
    /// (`00 00 01 08 00 01 <mode>`).
    public static func decodeEIS(param8EReply payload: [UInt8]) -> DJIStabilizationMode? {
        guard let value = singleByteValue(from: payload, expectedPID: .eis) else { return nil }
        return DJIStabilizationMode(rawValue: value)
    }

    /// Decodes `0x02/0x8E` PID `0x000A` Voice Control state (`00 00 01 0A 00 01 <state>`).
    public static func decodeVoiceControl(param8EReply payload: [UInt8]) -> DJIVoiceControlState? {
        guard let value = singleByteValue(from: payload, expectedPID: .voiceControl) else {
            return nil
        }
        return DJIVoiceControlState(wireByte: value)
    }

    /// Decodes `0x02/0x8E` PID `0x000E` Voice Control language (`00 00 01 0E 00 01 <lang>`).
    public static func decodeVoiceLanguage(param8EReply payload: [UInt8]) -> DJIVoiceControlLanguage? {
        guard let value = singleByteValue(from: payload, expectedPID: .voiceLanguage) else {
            return nil
        }
        return DJIVoiceControlLanguage(rawValue: value)
    }

    /// Decodes `0x02/0x8E` PID `0x0018` Loop Duration (`00 00 01 18 00 04 <sec:u16-LE> <u0> <u1>`).
    /// Strictly read-only; retains the 2 unresolved upper bytes for diagnostics.
    public static func decodeLoopDuration(param8EReply payload: [UInt8]) -> DJILoopRecordingReading? {
        guard let parsed = CameraParam.parseBlobReply(payload),
              parsed.pid == DJIExtendedCameraParam.loopDuration.rawValue,
              parsed.value.count == 4
        else { return nil }
        let rawSeconds = UInt16(parsed.value[0]) | (UInt16(parsed.value[1]) << 8)
        guard let duration = DJILoopRecordingDuration(rawValue: rawSeconds) else { return nil }
        return DJILoopRecordingReading(
            duration: duration,
            unresolvedUpperBytes: [parsed.value[2], parsed.value[3]]
        )
    }

    /// Decodes `0x02/0x8E` PID `0x0034` Auto Shutter Max (`00 00 01 34 00 01 <val>`).
    public static func decodeAutoShutterMax(param8EReply payload: [UInt8]) -> DJIAutoShutterMax? {
        guard let value = singleByteValue(from: payload, expectedPID: .autoShutterMax) else {
            return nil
        }
        return DJIAutoShutterMax(rawValue: value)
    }

    /// Decodes a 7-byte `cam_auto_aperture_range` / `0x004D` value (`@3` min u16-LE, `@5` max u16-LE).
    public static func decodeAutoApertureRange(value: [UInt8]) -> DJIAutoApertureRange? {
        guard value.count >= DJIAutoApertureRange.valueByteCount else { return nil }
        let minHundredths = Int(UInt16(value[3]) | (UInt16(value[4]) << 8))
        let maxHundredths = Int(UInt16(value[5]) | (UInt16(value[6]) << 8))
        return DJIAutoApertureRange(minHundredths: minHundredths, maxHundredths: maxHundredths)
    }

    /// Decodes `0x02/0x8E` PID `0x004D` Auto Aperture Range GET reply
    /// (`00 00 01 4D 00 07 <7-byte value>`).
    public static func decodeAutoApertureRange(param8EReply payload: [UInt8]) -> DJIAutoApertureRange? {
        guard let parsed = CameraParam.parseBlobReply(payload),
              parsed.pid == DJIExtendedCameraParam.autoApertureRange.rawValue,
              parsed.value.count == DJIAutoApertureRange.valueByteCount
        else { return nil }
        return decodeAutoApertureRange(value: parsed.value)
    }

    /// Decodes DJI R SDK `1D/02` thermal state from raw status push payload byte `@30`.
    public static func decodeThermalState(rsdk1D02Payload payload: [UInt8]) -> DJIRSDKThermalState? {
        guard payload.count > DJIRSDKThermalState.payloadOffset else { return nil }
        return DJIRSDKThermalState(rawValue: payload[DJIRSDKThermalState.payloadOffset])
    }

    /// Decodes DJI R SDK `1D/02` thermal state from an inbound status-push DUML frame
    /// (`cmdSet == 0x1D`, `cmdId == 0x02`, inbound to app, push flags `0x00` or `0x40`).
    /// Rejects command replies (`0xC0`/`0x80`), outbound app frames, and misdirected frames so a
    /// non-status `1D/02` reply can never overwrite an active thermal warning.
    public static func decodeThermalState(frame: Duml.Frame) -> DJIRSDKThermalState? {
        guard frame.cmdSet == DJIRSDKThermalState.cmdSet,
              frame.cmdId == DJIRSDKThermalState.cmdId,
              frame.sender != Duml.senderApp,
              frame.receiver == Duml.senderApp,
              frame.flags == Duml.flagNotify || frame.flags == Duml.flagRequest
        else { return nil }
        return decodeThermalState(rsdk1D02Payload: frame.payload)
    }

    private static func singleByteValue(
        from payload: [UInt8],
        expectedPID: DJIExtendedCameraParam
    ) -> UInt8? {
        guard let parsed = CameraParam.parseBlobReply(payload),
              parsed.pid == expectedPID.rawValue,
              parsed.value.count == 1
        else { return nil }
        return parsed.value[0]
    }
}

/// Aggregated read-only extended telemetry snapshot updated from inbound DUML frames.
public struct DJIExtendedTelemetrySnapshot: Equatable, Hashable, Sendable {
    public var timecode: CameraTimecode?
    public var eisMode: DJIStabilizationMode?
    public var voiceControl: DJIVoiceControlState?
    public var voiceLanguage: DJIVoiceControlLanguage?
    public var loopRecording: DJILoopRecordingReading?
    public var autoShutterMax: DJIAutoShutterMax?
    public var autoApertureRange: DJIAutoApertureRange?
    public var thermalState: DJIRSDKThermalState?

    public init(
        timecode: CameraTimecode? = nil,
        eisMode: DJIStabilizationMode? = nil,
        voiceControl: DJIVoiceControlState? = nil,
        voiceLanguage: DJIVoiceControlLanguage? = nil,
        loopRecording: DJILoopRecordingReading? = nil,
        autoShutterMax: DJIAutoShutterMax? = nil,
        autoApertureRange: DJIAutoApertureRange? = nil,
        thermalState: DJIRSDKThermalState? = nil
    ) {
        self.timecode = timecode
        self.eisMode = eisMode
        self.voiceControl = voiceControl
        self.voiceLanguage = voiceLanguage
        self.loopRecording = loopRecording
        self.autoShutterMax = autoShutterMax
        self.autoApertureRange = autoApertureRange
        self.thermalState = thermalState
    }

    /// Applies a single inbound DUML frame to this read-only telemetry snapshot.
    /// Returns `true` when a recognized extended telemetry field was decoded and updated.
    @discardableResult
    public mutating func apply(_ frame: Duml.Frame) -> Bool {
        switch (frame.cmdSet, frame.cmdId) {
        case (DJINamedPropertyCodec.cmdSet, DJINamedPropertyCodec.cmdId):
            guard let push = DJINamedPropertyCodec.parsePush(frame: frame) else { return false }
            switch push.name {
            case DJIExtendedTelemetryDecoder.timecodeSubscribeKey:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeTimecodeInfo(push.value) else {
                    return false
                }
                timecode = decoded
                return true
            case DJIAutoApertureRange.subscribeKey:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeAutoApertureRange(value: push.value) else {
                    return false
                }
                autoApertureRange = decoded
                return true
            default:
                return false
            }

        case (0x02, 0x8E):
            guard Duml.isCommandReply(frame.flags),
                  let parsed = CameraParam.parseBlobReply(frame.payload),
                  let param = DJIExtendedCameraParam(rawValue: parsed.pid)
            else { return false }
            switch param {
            case .eis:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeEIS(param8EReply: frame.payload) else {
                    return false
                }
                eisMode = decoded
                return true
            case .voiceControl:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeVoiceControl(param8EReply: frame.payload) else {
                    return false
                }
                voiceControl = decoded
                return true
            case .voiceLanguage:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeVoiceLanguage(param8EReply: frame.payload) else {
                    return false
                }
                voiceLanguage = decoded
                return true
            case .loopDuration:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeLoopDuration(param8EReply: frame.payload) else {
                    return false
                }
                loopRecording = decoded
                return true
            case .autoShutterMax:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeAutoShutterMax(param8EReply: frame.payload) else {
                    return false
                }
                autoShutterMax = decoded
                return true
            case .autoApertureRange:
                guard let decoded = DJIExtendedTelemetryDecoder.decodeAutoApertureRange(param8EReply: frame.payload) else {
                    return false
                }
                autoApertureRange = decoded
                return true
            }

        case (DJIRSDKThermalState.cmdSet, DJIRSDKThermalState.cmdId):
            guard let decoded = DJIExtendedTelemetryDecoder.decodeThermalState(frame: frame) else {
                return false
            }
            thermalState = decoded
            return true

        default:
            return false
        }
    }
}

// MARK: - Transient reply classification & mode-scoped support tracking

/// Classification of DJI command reply status byte `@0` for capability-support caching.
///
/// Wire policy:
/// - `0xD9` (wrong state), `0xDF`, and `0xE3` (frequently returned during playback or mode
///   transitions) are strictly **transient / state-dependent** and MUST NEVER be cached as
///   permanently unsupported.
/// - Only explicit `0xE0` indicates an unsupported command/PID, and even `0xE0` is **mode-scoped**
///   (never cached permanently across shooting-mode changes or reconnects).
public enum DJICommandReplyClass: Equatable, Hashable, Sendable {
    case ok
    case transientStateDependent(code: UInt8)
    case unsupportedInCurrentMode
    case otherError(code: UInt8)
    case malformed

    /// Transient DJI status bytes that must NEVER be cached as unsupported.
    public static let transientStatusCodes: Set<UInt8> = [0xD9, 0xDF, 0xE3]
    /// Explicit DJI "unsupported" status byte (still mode-scoped, never permanent across modes).
    public static let unsupportedStatusCode: UInt8 = 0xE0

    public var isSuccess: Bool {
        self == .ok
    }

    public var isTransient: Bool {
        if case .transientStateDependent = self { return true }
        return false
    }

    public var isUnsupportedReply: Bool {
        self == .unsupportedInCurrentMode
    }

    /// Always `false`: neither transient errors (`D9`/`DF`/`E3`) nor mode-dependent `E0` replies
    /// may ever be cached permanently across modes or sessions.
    public var mayCacheAsPermanentlyUnsupported: Bool {
        false
    }

    /// `true` ONLY for explicit `0xE0` replies, and ONLY for the active shooting mode until
    /// invalidated by a mode transition, disconnect, or subsequent `0x00` reply.
    public var mayCacheUnsupportedForCurrentModeOnly: Bool {
        self == .unsupportedInCurrentMode
    }
}

/// Stateless classifier for DJI command reply status bytes / payloads.
public enum DJICommandReplyClassifier {
    public static func classify(statusByte: UInt8) -> DJICommandReplyClass {
        switch statusByte {
        case 0x00:
            return .ok
        case 0xD9, 0xDF, 0xE3:
            return .transientStateDependent(code: statusByte)
        case 0xE0:
            return .unsupportedInCurrentMode
        default:
            return .otherError(code: statusByte)
        }
    }

    public static func classify(payload: [UInt8]) -> DJICommandReplyClass {
        guard let first = payload.first else { return .malformed }
        return classify(statusByte: first)
    }
}

/// Mode-scoped command/PID unsupported tracker that enforces DJI transient-reply hygiene:
/// - Ignores `0xD9`, `0xDF`, and `0xE3` (never caches them as unsupported).
/// - Records `0xE0` ONLY when associated with a known `ShootingMode`, and drops cached entries
///   automatically whenever `currentMode` changes or `invalidateAll()` is called.
public struct DJIModeScopedUnsupportedTracker: Equatable, Sendable {
    public struct CommandKey: Equatable, Hashable, Sendable {
        public let cmdSet: UInt8
        public let cmdId: UInt8
        public let pid: UInt16?

        public init(cmdSet: UInt8, cmdId: UInt8, pid: UInt16? = nil) {
            self.cmdSet = cmdSet
            self.cmdId = cmdId
            self.pid = pid
        }

        public static func param8E(_ pid: UInt16) -> CommandKey {
            CommandKey(cmdSet: 0x02, cmdId: 0x8E, pid: pid)
        }
    }

    private var trackedMode: ShootingMode?
    private var unsupportedInTrackedMode: Set<CommandKey> = []

    public init() {}

    /// Clears all mode-scoped `0xE0` entries (call on mode change, playback exit, or disconnect).
    public mutating func invalidateAll() {
        trackedMode = nil
        unsupportedInTrackedMode.removeAll()
    }

    /// Updates the active shooting mode, automatically invalidating any `0xE0` entries learned in
    /// the prior mode so `0xE0` never persists across mode transitions.
    public mutating func setCurrentMode(_ mode: ShootingMode?) {
        guard mode != trackedMode else { return }
        trackedMode = mode
        unsupportedInTrackedMode.removeAll()
    }

    /// Records a command reply payload for `key` in `mode` and returns its classification.
    @discardableResult
    public mutating func recordReply(
        payload: [UInt8],
        for key: CommandKey,
        in mode: ShootingMode?
    ) -> DJICommandReplyClass {
        setCurrentMode(mode)
        let classification = DJICommandReplyClassifier.classify(payload: payload)
        switch classification {
        case .ok:
            unsupportedInTrackedMode.remove(key)
        case .unsupportedInCurrentMode:
            if mode != nil {
                unsupportedInTrackedMode.insert(key)
            }
        case .transientStateDependent, .otherError, .malformed:
            break
        }
        return classification
    }

    /// Returns `true` ONLY if explicit `0xE0` was observed for `key` in the exact current `mode`.
    public func isUnsupported(_ key: CommandKey, in mode: ShootingMode?) -> Bool {
        guard let mode, mode == trackedMode else { return false }
        return unsupportedInTrackedMode.contains(key)
    }
}

// MARK: - Model-specific wire & mechanical policy constants

/// Model-aware DJI gimbal pan reach constants and unwrap guard.
///
/// Pocket 4 Pro's usable mechanical pan span is `-62°...+218°` (gap midpoint `-102°`, distinct
/// from OpenCine's Pocket 3 default `GimbalReach` `-48°...+225°`).
public enum DJIGimbalPanPolicy {
    /// Wire-confirmed usable unwrapped pan range on Osmo Pocket 4 Pro (`-62° ... +218°`).
    public static let pocket4ProPanMinDeg: Double = -62.0
    public static let pocket4ProPanMaxDeg: Double = 218.0
    public static let pocket4ProUsablePanRangeDeg: ClosedRange<Double> =
        pocket4ProPanMinDeg...pocket4ProPanMaxDeg

    /// Midpoint of Pocket 4 Pro's unreachable pan stop arc (`-142°` to `-62°`) in raw `±180°` yaw.
    public static let pocket4ProGapMidDeg: Double =
        (pocket4ProPanMaxDeg + pocket4ProPanMinDeg - 360.0) / 2.0

    /// Returns the usable unwrapped pan bounds for `model`.
    public static func usablePanRange(for model: CameraModel?) -> ClosedRange<Double> {
        if model?.isPocket4Pro == true {
            return pocket4ProUsablePanRangeDeg
        }
        return GimbalReach.panMinDeg...GimbalReach.panMaxDeg
    }

    /// Returns the raw-yaw wrap seam midpoint for `model`.
    public static func gapMidDeg(for model: CameraModel?) -> Double {
        if model?.isPocket4Pro == true {
            return pocket4ProGapMidDeg
        }
        return GimbalReach.gapMidDeg
    }

    /// Unwraps raw `0x04/0x05` yaw (`-180°...+180°`) into the continuous pan domain for `model`
    /// without clamping, preserving out-of-range readings for safety checks.
    public static func unwrapYaw(_ rawDeg: Double, for model: CameraModel?) -> Double {
        guard rawDeg.isFinite else { return .nan }
        let seam = gapMidDeg(for: model)
        return rawDeg < seam ? rawDeg + 360.0 : rawDeg
    }

    /// Returns `true` when `unwrappedDeg` lies within `model`'s usable mechanical pan range.
    public static func isWithinUsablePan(_ unwrappedDeg: Double, for model: CameraModel?) -> Bool {
        guard unwrappedDeg.isFinite else { return false }
        return usablePanRange(for: model).contains(unwrappedDeg)
    }

    /// Clamps `deg` into `model`'s usable unwrapped pan bounds (`-62°...+218°` on Pocket 4 Pro;
    /// `-48°...+225°` on Pocket 3 / default).
    public static func clampPan(_ deg: Double, for model: CameraModel?) -> Double {
        let range = usablePanRange(for: model)
        return min(max(deg, range.lowerBound), range.upperBound)
    }

    /// Builds a model-aware `0x04/0x14` timed gimbal target frame enforcing `usablePanRange(for:)`.
    /// Avoids OpenCine's Pocket-3-only `-48°...+225°` guard so Pocket 4 Pro can reach `-62°..<-48°`
    /// while strictly rejecting any target past its verified `+218°` soft-hang boundary.
    public static func makeTimedTargetFrame(
        yawDeg: Double,
        nativePitchDeg: Double,
        duration: TimeInterval,
        for model: CameraModel?,
        seq: UInt16 = 0,
        nativePitch wire: GimbalNativePitchWire = .wrapped
    ) -> Duml.Frame? {
        let panRange = usablePanRange(for: model)
        guard yawDeg.isFinite, nativePitchDeg.isFinite, duration.isFinite,
              panRange.contains(yawDeg),
              wire.range.contains(nativePitchDeg),
              duration >= 0.1, duration <= 25.5,
              abs(duration * 10 - (duration * 10).rounded()) < 1e-6
        else { return nil }
        if let frame = Commands.gimbalTimedTarget(
            yawDeg: yawDeg,
            nativePitchDeg: nativePitchDeg,
            duration: duration,
            seq: seq,
            nativePitch: wire
        ) {
            return frame
        }
        let yawTenths = Int16(clamping: Int((yawDeg * 10).rounded()))
        let pitchTenths = Int16(clamping: Int((nativePitchDeg * 10).rounded()))
        let yawBits = UInt16(bitPattern: yawTenths)
        let pitchBits = UInt16(bitPattern: pitchTenths)
        let payload: [UInt8] = [
            UInt8(yawBits & 0xFF), UInt8(yawBits >> 8),
            0x00, 0x00,
            UInt8(pitchBits & 0xFF), UInt8(pitchBits >> 8),
            0x05,
            UInt8((duration * 10).rounded()),
        ]
        return Duml.Frame(
            sender: Duml.senderApp,
            receiver: 0x04,
            seq: seq,
            flags: Duml.flagNotify,
            cmdSet: 0x04,
            cmdId: 0x14,
            payload: payload
        )
    }
}

/// Wire byte-offset guard for DJI `0x02/0xBF` media favorite (star) SET payloads.
///
/// Standard Osmo bodies (Pocket 3 / Pocket 4 / Pocket 4 Pro / Nano) place the `on/off` flag at
/// byte offset `11` (`01 01 <handle:u32-LE> <counter:u32-LE> 00 <on> 00 00 00`).
/// Osmo Action 6 moves the `on/off` flag to byte offset `1` and holds byte `11` fixed at `0x01`
/// (`01 <on> <handle:u32-LE> 01 00 00 00 00 01 00 00 00`).
public enum DJIMediaFavoriteWirePolicy {
    public enum PayloadLayout: Equatable, Hashable, Sendable {
        case standardByte11
        case action6Byte1
    }

    public static let cmdSet: UInt8 = 0x02
    public static let cmdId: UInt8 = 0xBF
    public static let payloadLength: Int = 15
    public static let action6FavoriteByteOffset: Int = 1
    public static let standardFavoriteByteOffset: Int = 11

    public static func layout(for model: CameraModel?) -> PayloadLayout {
        model?.isAction6 == true ? .action6Byte1 : .standardByte11
    }

    public static func favoriteByteOffset(for model: CameraModel?) -> Int {
        switch layout(for: model) {
        case .action6Byte1: action6FavoriteByteOffset
        case .standardByte11: standardFavoriteByteOffset
        }
    }

    /// Validates that a `0x02/0xBF` SET payload matches the expected model-specific byte offset
    /// (`@1` on Action 6 vs `@11` on Pocket/Nano) and fixed guard bytes.
    public static func isValidSetFavoritePayload(
        _ payload: [UInt8],
        on: Bool,
        for model: CameraModel?
    ) -> Bool {
        guard payload.count == payloadLength, payload[0] == 0x01 else { return false }
        let flagByte: UInt8 = on ? 0x01 : 0x00
        switch layout(for: model) {
        case .action6Byte1:
            return payload[action6FavoriteByteOffset] == flagByte
                && payload[standardFavoriteByteOffset] == 0x01
                && Array(payload[6..<payloadLength]) == [0x01, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]
        case .standardByte11:
            return payload[action6FavoriteByteOffset] == 0x01
                && payload[10] == 0x00
                && payload[standardFavoriteByteOffset] == flagByte
                && Array(payload[12..<payloadLength]) == [0x00, 0x00, 0x00]
        }
    }
}
