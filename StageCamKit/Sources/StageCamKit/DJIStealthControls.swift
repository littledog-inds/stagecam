import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Physical camera-body tally / recording status LED state for dark-auditorium shoots.
public enum DJITallyLEDState: String, CaseIterable, Codable, Hashable, Sendable {
    case off
    case on

    public var label: String {
        switch self {
        case .off: "Off"
        case .on: "On"
        }
    }
}

/// Physical camera-body system beep / prompt-tone volume state.
public enum DJIBeepVolumeState: String, CaseIterable, Codable, Hashable, Sendable {
    case muted
    case low
    case medium
    case high

    public var label: String {
        switch self {
        case .muted: "Muted"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    public var isMuted: Bool {
        self == .muted
    }
}

/// One remote auditorium-stealth camera body setting.
public enum DJIStealthSetting: Equatable, Hashable, Sendable {
    case tallyLED(DJITallyLEDState)
    case beepVolume(DJIBeepVolumeState)

    public var label: String {
        switch self {
        case .tallyLED(let state): "Tally LED \(state.label)"
        case .beepVolume(let state): "Beep \(state.label)"
        }
    }

    public var commandName: String {
        switch self {
        case .tallyLED: "setTallyLED"
        case .beepVolume: "setBeepVolume"
        }
    }

    public var detail: String {
        switch self {
        case .tallyLED(let state): state.label
        case .beepVolume(let state): state.label
        }
    }
}

/// Hardware-verified DUML command binding for one stealth setting value.
///
/// Only construct from isolated physical packet captures verified against real hardware
/// (see `docs/protocols/dji-stealth-duml.md`). Never fabricate speculative PIDs or opcodes.
public enum DJIStealthWireCommand: Equatable, Hashable, Sendable {
    /// Keyed camera parameter write (`0x02/0x8E`): `01 01 <pid:u16-LE> <len:u8> <value...>`.
    case param8E(pid: UInt16, value: [UInt8])
    /// Dedicated camera command-set write (`0x02/<cmdId>`).
    case cameraOpcode(cmdId: UInt8, payload: [UInt8])

    public var expectedCmdSet: UInt8 { 0x02 }

    public var expectedCmdId: UInt8 {
        switch self {
        case .param8E: 0x8E
        case .cameraOpcode(let cmdId, _): cmdId
        }
    }

    /// Keyed `0x02/0x8E` SET acknowledgments are strictly a lone status byte (`[0x00]` on success).
    public var requiresSingleByteAck: Bool {
        expectedCmdId == 0x8E
    }

    /// Opcodes forbidden in `.cameraOpcode` stealth bindings:
    /// - `0x01` (shutter / TimeLapse trigger), `0x02` (record start/stop)
    /// - `0x0C` (enter/exit playback), `0xE1` (shooting mode — can freeze bodies on unverified values)
    /// - `0x8E` (must use `.param8E(pid:value:)` so PID framing and 1-byte ACK rules are enforced)
    public static let forbiddenCameraOpcodes: Set<UInt8> = [0x01, 0x02, 0x0C, 0x8E, 0xE1]

    public var isValid: Bool {
        switch self {
        case .param8E(_, let value):
            return !value.isEmpty && value.count <= 255
        case .cameraOpcode(let cmdId, let payload):
            return !Self.forbiddenCameraOpcodes.contains(cmdId) && payload.count <= 900
        }
    }

    /// Encodes the DUML SET request frame, or returns `nil` if the binding payload is malformed.
    public func makeSetFrame(seq: UInt16 = 0) -> Duml.Frame? {
        guard isValid else { return nil }
        switch self {
        case .param8E(let pid, let value):
            var payload: [UInt8] = [
                0x01, 0x01,
                UInt8(pid & 0xFF),
                UInt8((pid >> 8) & 0xFF),
                UInt8(value.count),
            ]
            payload.append(contentsOf: value)
            return Duml.Frame(
                sender: Duml.senderApp,
                receiver: Duml.rxCamera,
                seq: seq,
                flags: Duml.flagRequest,
                cmdSet: 0x02,
                cmdId: 0x8E,
                payload: payload
            )
        case .cameraOpcode(let cmdId, let payload):
            return Duml.Frame(
                sender: Duml.senderApp,
                receiver: Duml.rxCamera,
                seq: seq,
                flags: Duml.flagRequest,
                cmdSet: 0x02,
                cmdId: cmdId,
                payload: payload
            )
        }
    }

    /// Encodes a read-only `0x02/0x8E` GET request frame (`00 01 <pid:u16-LE>`) when applicable.
    public func makeGetFrame(seq: UInt16 = 0) -> Duml.Frame? {
        guard case .param8E(let pid, _) = self else { return nil }
        return DJIStealthWireCodec.encodeGetFrame(pid: pid, seq: seq)
    }
}

/// Hardware-verified DUML wire profile for camera-body Tally LED and Beep/Sound Mute controls.
///
/// Any setting whose binding dictionary is `nil` (or missing a valid target command) is gated off
/// and never transmitted on the wire.
public struct DJIStealthWireProfile: Equatable, Hashable, Sendable {
    public let tallyLED: [DJITallyLEDState: DJIStealthWireCommand]?
    public let beepVolume: [DJIBeepVolumeState: DJIStealthWireCommand]?
    public let tallyLEDGetPID: UInt16?
    public let beepVolumeGetPID: UInt16?
    public let verificationEvidence: String

    public init(
        tallyLED: [DJITallyLEDState: DJIStealthWireCommand]? = nil,
        beepVolume: [DJIBeepVolumeState: DJIStealthWireCommand]? = nil,
        tallyLEDGetPID: UInt16? = nil,
        beepVolumeGetPID: UInt16? = nil,
        verificationEvidence: String
    ) {
        self.tallyLED = tallyLED
        self.beepVolume = beepVolume
        self.tallyLEDGetPID = tallyLEDGetPID
        self.beepVolumeGetPID = beepVolumeGetPID
        self.verificationEvidence = verificationEvidence
    }

    /// Default unverified profile: emits zero DUML stealth frames until physical captures land.
    public static let unverified = DJIStealthWireProfile(
        tallyLED: nil,
        beepVolume: nil,
        tallyLEDGetPID: nil,
        beepVolumeGetPID: nil,
        verificationEvidence: "No hardware-verified DUML LED or beep/sound capture exists yet (see docs/protocols/dji-stealth-duml.md)."
    )

    public func setCommand(for setting: DJIStealthSetting) -> DJIStealthWireCommand? {
        let candidate: DJIStealthWireCommand?
        switch setting {
        case .tallyLED(let state):
            candidate = tallyLED?[state]
        case .beepVolume(let state):
            candidate = beepVolume?[state]
        }
        guard let candidate, candidate.isValid else { return nil }
        return candidate
    }

    /// Requires both `.off` and `.on` verified wire commands so operators can safely restore LEDs.
    public var supportsTallyLED: Bool {
        setCommand(for: .tallyLED(.off)) != nil && setCommand(for: .tallyLED(.on)) != nil
    }

    /// Requires `.muted` plus at least one audible level so operators can safely unmute after a show.
    public var supportsBeepVolume: Bool {
        setCommand(for: .beepVolume(.muted)) != nil
            && offeredBeepVolumes.contains(where: { !$0.isMuted })
    }

    /// Canonical list of beep volume levels backed by valid verified wire bindings.
    public var offeredBeepVolumes: [DJIBeepVolumeState] {
        DJIBeepVolumeState.allCases.filter { setCommand(for: .beepVolume($0)) != nil }
    }

    public var supportsAnyControl: Bool {
        supportsTallyLED || supportsBeepVolume
    }

    /// True if at least one Auditorium Stealth action (`tallyLED(.off)` or `beepVolume(.muted)`)
    /// has a verified wire command.
    public var supportsAuditoriumStealthPreset: Bool {
        setCommand(for: .tallyLED(.off)) != nil || setCommand(for: .beepVolume(.muted)) != nil
    }
}

/// Honest verification status surfaced in the UI for each stealth control.
public enum DJIStealthVerificationStatus: String, Equatable, Hashable, Sendable {
    case verified
    case unverifiedDUML
    case unsupported

    public var badgeLabel: String {
        switch self {
        case .verified: "Verified"
        case .unverifiedDUML: "Unverified DUML"
        case .unsupported: "Unsupported"
        }
    }
}

/// Model-gated stealth control capabilities derived strictly from verified DUML wire bindings.
///
/// Production builds NEVER emit speculative DUML bytes for uncaptured models (Pocket 4 Pro,
/// Pocket 3, Osmo Nano, Action 6) and instead surface `"Unverified DUML"` with onboard fallback
/// instructions.
public struct DJIStealthCapability: Equatable, Hashable, Sendable {
    public let modelName: String
    public let isSupportedBody: Bool
    public let tallyLEDStatus: DJIStealthVerificationStatus
    public let beepVolumeStatus: DJIStealthVerificationStatus
    public let wireProfile: DJIStealthWireProfile
    public let onboardGuidance: String

    public init(
        modelName: String,
        isSupportedBody: Bool,
        tallyLEDStatus: DJIStealthVerificationStatus,
        beepVolumeStatus: DJIStealthVerificationStatus,
        wireProfile: DJIStealthWireProfile,
        onboardGuidance: String
    ) {
        self.modelName = modelName
        self.isSupportedBody = isSupportedBody
        self.tallyLEDStatus = tallyLEDStatus
        self.beepVolumeStatus = beepVolumeStatus
        self.wireProfile = wireProfile
        self.onboardGuidance = onboardGuidance
    }

    public var supportsTallyLED: Bool {
        isSupportedBody && tallyLEDStatus == .verified && wireProfile.supportsTallyLED
    }

    public var supportsBeepVolume: Bool {
        isSupportedBody && beepVolumeStatus == .verified && wireProfile.supportsBeepVolume
    }

    public var offeredBeepVolumes: [DJIBeepVolumeState] {
        supportsBeepVolume ? wireProfile.offeredBeepVolumes : []
    }

    public var supportsAnyControl: Bool {
        supportsTallyLED || supportsBeepVolume
    }

    public var supportsAuditoriumStealth: Bool {
        isSupportedBody && (
            (tallyLEDStatus == .verified && wireProfile.setCommand(for: .tallyLED(.off)) != nil)
                || (beepVolumeStatus == .verified && wireProfile.setCommand(for: .beepVolume(.muted)) != nil)
        )
    }

    /// Overall verification badge shown in `CameraInspectorView`.
    public var overallStatus: DJIStealthVerificationStatus {
        guard isSupportedBody else { return .unsupported }
        if supportsTallyLED || supportsBeepVolume || supportsAuditoriumStealth {
            return .verified
        }
        if tallyLEDStatus == .unverifiedDUML || beepVolumeStatus == .unverifiedDUML {
            return .unverifiedDUML
        }
        return .unsupported
    }

    public var statusBadgeText: String {
        overallStatus.badgeLabel
    }

    public var statusExplanation: String {
        switch overallStatus {
        case .verified:
            if supportsTallyLED && supportsBeepVolume {
                return "Hardware-verified DUML tally LED and beep controls are available while stopped."
            } else if supportsTallyLED {
                return "Hardware-verified DUML tally LED control is available while stopped; system beep mute is not yet verified on \(modelName)."
            } else if supportsBeepVolume {
                return "Hardware-verified DUML system beep mute is available while stopped; tally LED control is not yet verified on \(modelName)."
            } else {
                return "Hardware-verified Auditorium Stealth preset is available while stopped."
            }
        case .unverifiedDUML:
            return "Remote LED and beep DUML bytes are not yet hardware-verified for \(modelName). No unverified packets are sent."
        case .unsupported:
            return "\(modelName) does not support remote DJI Osmo stealth controls."
        }
    }

    /// Resolves hardware-verified stealth capabilities for `model`.
    ///
    /// - Parameters:
    ///   - model: Resolved OpenCine `CameraModel`.
    ///   - verifiedProfileOverride: Optional hardware-verified profile override (used by unit tests
    ///     or future bench verification harnesses; ignored for non-Osmo drone models).
    public static func make(
        for model: CameraModel,
        verifiedProfileOverride: DJIStealthWireProfile? = nil
    ) -> DJIStealthCapability {
        guard !model.isDrone else {
            return DJIStealthCapability(
                modelName: model.name,
                isSupportedBody: false,
                tallyLEDStatus: .unsupported,
                beepVolumeStatus: .unsupported,
                wireProfile: .unverified,
                onboardGuidance: "Remote auditorium stealth is only available for supported DJI Osmo cameras."
            )
        }

        let profile = verifiedProfileOverride ?? verifiedProfile(for: model) ?? .unverified
        let ledStatus: DJIStealthVerificationStatus =
            profile.setCommand(for: .tallyLED(.off)) != nil ? .verified : .unverifiedDUML
        let beepStatus: DJIStealthVerificationStatus =
            profile.setCommand(for: .beepVolume(.muted)) != nil ? .verified : .unverifiedDUML

        return DJIStealthCapability(
            modelName: model.name,
            isSupportedBody: true,
            tallyLEDStatus: ledStatus,
            beepVolumeStatus: beepStatus,
            wireProfile: profile,
            onboardGuidance: onboardGuidance(for: model)
        )
    }

    /// Production registry of hardware-verified stealth wire profiles.
    ///
    /// Currently returns `nil` for Pocket 4 Pro, Pocket 3, Osmo Nano, and Action 6 because neither
    /// pinned OpenCine (`eb302d29`) nor public Osmo captures contain verified
    /// DUML wire bytes for camera-body LEDs or system beep mute (see `docs/protocols/dji-stealth-duml.md`).
    public static func verifiedProfile(for model: CameraModel) -> DJIStealthWireProfile? {
        _ = model
        return nil
    }

    private static func onboardGuidance(for model: CameraModel) -> String {
        switch model.name {
        case "Osmo Pocket 3":
            "Swipe down. Open Settings → LEDs and Settings → Sounds."
        case "Osmo Pocket 4 Pro":
            "Open Control Center → Sounds. The manual lists no LED setting. Check the light before the show."
        case "Osmo Nano":
            "Open Vision Dock → System Settings → LED. The manual lists no Sounds setting. Check for beeps before the show."
        case "Osmo Action 6":
            "Cover the LEDs with tape. Mute Sounds. Use Single Screen Preview on the rear screen. Set Scrn Off When Rec to 3 s for video. Check that the front screen stays dark before the show."
        default:
            "Check the camera manual for light and sound settings."
        }
    }
}

/// Strict ACK classification returned by `DJIStealthWireCodec.decodeAckReply`.
public enum DJIStealthAckResult: Equatable, Hashable, Sendable {
    /// Positive camera ACK (`0x00`). Only this result may confirm stealth state.
    case accepted
    /// Camera explicitly reported `0xE0` (command unsupported by firmware).
    case unsupportedByFirmware
    /// Camera explicitly refused with non-zero DUML status code.
    case rejected(code: UInt8, reason: String)
    /// Matched reply frame carried an empty or structurally invalid ACK payload.
    case malformed(String)
    /// Frame was not a matching command reply for the expected opcode/sequence.
    case unmatched
}

/// Pure DUML wire encoder and strict ACK/GET reply decoder for DJI stealth controls.
public enum DJIStealthWireCodec {
    /// Encodes a stealth SET command frame strictly from a verified `DJIStealthWireProfile`.
    /// Returns `nil` when `profile` has no valid verified binding for `setting`.
    public static func encodeSetFrame(
        _ setting: DJIStealthSetting,
        profile: DJIStealthWireProfile,
        seq: UInt16 = 0
    ) -> Duml.Frame? {
        guard let command = profile.setCommand(for: setting) else { return nil }
        return command.makeSetFrame(seq: seq)
    }

    /// Encodes a read-only `0x02/0x8E` GET frame (`00 01 <pid:u16-LE>`).
    public static func encodeGetFrame(pid: UInt16, seq: UInt16 = 0) -> Duml.Frame {
        Duml.Frame(
            sender: Duml.senderApp,
            receiver: Duml.rxCamera,
            seq: seq,
            flags: Duml.flagRequest,
            cmdSet: 0x02,
            cmdId: 0x8E,
            payload: [0x00, 0x01, UInt8(pid & 0xFF), UInt8((pid >> 8) & 0xFF)]
        )
    }

    /// Serializes a DUML frame including SOF (`0x55`), CRC-8 header, and trailing CRC-16.
    public static func encodeWireBytes(_ frame: Duml.Frame) -> [UInt8] {
        Duml.encode(frame)
    }

    /// Verifies a full inbound DUML reply frame against the transmitted command and sequence.
    public static func decodeAckReply(
        _ frame: Duml.Frame,
        expectedCommand: DJIStealthWireCommand,
        expectedSeq: UInt16
    ) -> DJIStealthAckResult {
        guard Duml.isCommandReply(frame.flags),
              frame.cmdSet == expectedCommand.expectedCmdSet,
              frame.cmdId == expectedCommand.expectedCmdId,
              frame.seq == expectedSeq
        else {
            return .unmatched
        }
        return decodeAckPayload(
            frame.payload,
            requireSingleByte: expectedCommand.requiresSingleByteAck
        )
    }

    /// Decodes a DUML camera ACK payload strictly. Empty payloads and multi-byte payloads on
    /// single-byte SET opcodes (such as `0x02/0x8E`) are `.malformed`, never accepted.
    public static func decodeAckPayload(
        _ payload: [UInt8],
        requireSingleByte: Bool = true
    ) -> DJIStealthAckResult {
        guard let status = payload.first else {
            return .malformed("Camera sent an empty ACK payload.")
        }
        if requireSingleByte && payload.count != 1 {
            return .malformed("Expected 1-byte SET ACK payload, received \(payload.count) bytes.")
        }
        let parsed = CameraReply.parse(payload)
        switch parsed {
        case .ok:
            return .accepted
        case .unsupported:
            return .unsupportedByFirmware
        case .wrongState, .badParameter, .other:
            return .rejected(code: status, reason: parsed.message)
        }
    }

    /// Parses a `0x02/0x8E` GET reply (`00 00 01 <pid:u16-LE> <len> <value...>`) for `expectedPID`.
    public static func decodeGetReply(_ payload: [UInt8], expectedPID: UInt16) -> [UInt8]? {
        guard let parsed = CameraParam.parseBlobReply(payload),
              parsed.pid == expectedPID
        else {
            return nil
        }
        return parsed.value
    }
}

/// ACK-verified stealth state for one DJI camera session.
///
/// Every field remains `nil` until confirmed by a valid positive camera ACK (`0x00`) or
/// verified readback reply, and resets to `nil` on disconnect/teardown.
public struct DJIStealthState: Equatable, Hashable, Sendable {
    public var tallyLED: DJITallyLEDState?
    public var beepVolume: DJIBeepVolumeState?

    public init(tallyLED: DJITallyLEDState? = nil, beepVolume: DJIBeepVolumeState? = nil) {
        self.tallyLED = tallyLED
        self.beepVolume = beepVolume
    }

    /// True only when BOTH Tally LED Off and System Beep Mute preset bindings are verified and ACK-confirmed.
    public func isAuditoriumStealthConfirmed(for capability: DJIStealthCapability) -> Bool {
        guard capability.isSupportedBody,
              capability.wireProfile.setCommand(for: .tallyLED(.off)) != nil,
              capability.wireProfile.setCommand(for: .beepVolume(.muted)) != nil
        else { return false }
        return tallyLED == .off && beepVolume == .muted
    }
}

/// Outcome of one per-camera DJI stealth control command.
public enum DJIStealthOutcome: Equatable, Hashable, Sendable {
    case confirmed(DJIStealthSetting)
    case unsupported(String)
    case skippedRecording(String)
    case skippedRecordingStateUnknown(String)
    case skippedDisconnected(String)
    case skippedBusy(String)
    case refused(String)
    case malformedReply(String)
    case timedOut
    case notSent(String)

    public var isSuccess: Bool {
        if case .confirmed = self { return true }
        return false
    }

    public var isUnsupported: Bool {
        if case .unsupported = self { return true }
        return false
    }

    public var userMessage: String? {
        switch self {
        case .confirmed:
            return nil
        case .unsupported(let msg),
             .skippedRecording(let msg),
             .skippedRecordingStateUnknown(let msg),
             .skippedDisconnected(let msg),
             .skippedBusy(let msg),
             .refused(let msg),
             .malformedReply(let msg),
             .notSent(let msg):
            return msg
        case .timedOut:
            return "Camera did not acknowledge the stealth command in time."
        }
    }
}

/// Per-camera outcome for one-tap Auditorium Stealth Mode.
public struct DJIStealthCameraResult: Identifiable, Equatable, Hashable, Sendable {
    public enum Status: Equatable, Hashable, Sendable {
        case applied(tallyLEDConfirmed: Bool, beepMutedConfirmed: Bool)
        case partial(applied: [DJIStealthSetting], failedReason: String)
        case unsupported(String)
        case skippedRecording
        case skippedRecordingStateUnknown
        case skippedDisconnected
        case skippedBusy
        case failed(String)

        /// True only when BOTH Tally LEDs Off and System Beeps Muted were ACK-confirmed.
        public var isFullSuccess: Bool {
            if case .applied(let led, let beep) = self {
                return led && beep
            }
            return false
        }

        public var isPartial: Bool {
            switch self {
            case .partial:
                return true
            case .applied(let led, let beep):
                return (led || beep) && !(led && beep)
            default:
                return false
            }
        }

        public var shortDescription: String {
            switch self {
            case .applied(let led, let beep):
                switch (led, beep) {
                case (true, true): return "LEDs off + muted"
                case (true, false): return "LEDs off only (beeps unverified)"
                case (false, true): return "muted only (LEDs unverified)"
                case (false, false): return "no changes"
                }
            case .partial(let applied, let reason):
                let done = applied.map(\.label).joined(separator: ", ")
                return "partial (\(done); \(reason))"
            case .unsupported:
                return "unverified/unsupported DUML"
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

/// Aggregated result of running one-tap Auditorium Stealth Mode across all DJI cameras in the kit.
public struct AuditoriumStealthSummary: Equatable, Hashable, Sendable {
    public let results: [DJIStealthCameraResult]

    public init(results: [DJIStealthCameraResult]) {
        self.results = results
    }

    public var appliedCount: Int {
        results.filter(\.status.isFullSuccess).count
    }

    public var partialCount: Int {
        results.filter(\.status.isPartial).count
    }

    public var unsupportedCount: Int {
        results.filter {
            if case .unsupported = $0.status { return true }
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
            if case .failed = $0.status { return true }
            return false
        }.count
    }

    /// True only when at least one camera was confirmed and no camera failed, partially failed,
    /// was skipped, or was unsupported.
    public var isFullSuccess: Bool {
        !results.isEmpty && results.allSatisfy(\.status.isFullSuccess)
    }

    public var summaryText: String {
        guard !results.isEmpty else {
            return "Auditorium Stealth: no DJI cameras in show kit."
        }
        var parts: [String] = []
        if appliedCount > 0 {
            parts.append("\(appliedCount) confirmed")
        }
        if partialCount > 0 {
            parts.append("\(partialCount) partial")
        }
        if unsupportedCount > 0 {
            parts.append("\(unsupportedCount) unverified/unsupported")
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
        return "Auditorium Stealth: \(parts.joined(separator: ", "))."
    }

    public var detailText: String? {
        let noteworthy = results.filter { !$0.status.isFullSuccess }
        guard !noteworthy.isEmpty else { return nil }
        return noteworthy
            .map { "\($0.nickname): \($0.status.shortDescription)" }
            .joined(separator: " · ")
    }
}
