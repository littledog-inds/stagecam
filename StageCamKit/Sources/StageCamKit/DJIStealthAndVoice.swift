import Foundation
import OpenCineDJI

/// Pure value-type precondition evaluators, reply decoders, and result summarizers for
/// Auditorium Stealth Mode (Tally LED & System Beep Mute) and Action 6 (`0x0018`) Voice Control
/// pre-show safety (`0x02/0x8E` PID `0x000A`).
public enum DJIStealthAndVoice {
    // MARK: - Auditorium Stealth

    public struct StealthAckReduction: Equatable, Sendable {
        public let outcome: DJIStealthOutcome
        public let nextState: DJIStealthState
        public let controlError: String?
        public let shouldClearControlError: Bool
        public let logStage: String
        public let logDetail: String
    }

    public struct AuditoriumStealthSummary: Equatable, Sendable {
        public let status: DJIStealthCameraResult.Status
        public let controlError: String?
        public let shouldClearControlError: Bool
    }

    public static func checkStealthPreconditions(
        nickname: String,
        isConnected: Bool,
        hasHealthyDatalink: Bool,
        isBusy: Bool,
        recording: RecordingState
    ) -> DJIStealthOutcome? {
        guard isConnected, hasHealthyDatalink else {
            return .skippedDisconnected("\(nickname) is not connected.")
        }
        guard !isBusy else {
            return .skippedBusy("\(nickname) is busy with another command.")
        }
        switch recording {
        case .stopped:
            return nil
        case .recording:
            return .skippedRecording("Stop \(nickname) before changing tally LED or beep settings.")
        case .unknown:
            return .skippedRecordingStateUnknown("\(nickname) recording state is unknown; wait for camera status before changing stealth settings.")
        }
    }

    public static func cameraResultStatus(forBlocked blocked: DJIStealthOutcome) -> DJIStealthCameraResult.Status {
        switch blocked {
        case .skippedRecording:
            return .skippedRecording
        case .skippedRecordingStateUnknown:
            return .skippedRecordingStateUnknown
        case .skippedDisconnected:
            return .skippedDisconnected
        case .skippedBusy:
            return .skippedBusy
        default:
            return .failed(blocked.userMessage ?? "Unavailable")
        }
    }

    public static func auditoriumStealthTargets(
        from capability: DJIStealthCapability
    ) -> [(setting: DJIStealthSetting, command: DJIStealthWireCommand)] {
        var targets: [(setting: DJIStealthSetting, command: DJIStealthWireCommand)] = []
        if let ledCmd = capability.wireProfile.setCommand(for: .tallyLED(.off)) {
            targets.append((.tallyLED(.off), ledCmd))
        }
        if let beepCmd = capability.wireProfile.setCommand(for: .beepVolume(.muted)) {
            targets.append((.beepVolume(.muted), beepCmd))
        }
        return targets
    }

    public static func clearingField(
        for setting: DJIStealthSetting,
        in state: DJIStealthState
    ) -> DJIStealthState {
        var next = state
        switch setting {
        case .tallyLED: next.tallyLED = nil
        case .beepVolume: next.beepVolume = nil
        }
        return next
    }

    public static func reduceStealthAckReply(
        replyFrame: Duml.Frame,
        command: DJIStealthWireCommand,
        expectedSeq: UInt16,
        setting: DJIStealthSetting,
        nickname: String,
        currentState: DJIStealthState
    ) -> StealthAckReduction {
        let decoded = DJIStealthWireCodec.decodeAckReply(
            replyFrame,
            expectedCommand: command,
            expectedSeq: expectedSeq
        )
        switch decoded {
        case .accepted:
            var next = currentState
            switch setting {
            case .tallyLED(let state): next.tallyLED = state
            case .beepVolume(let state): next.beepVolume = state
            }
            return StealthAckReduction(
                outcome: .confirmed(setting),
                nextState: next,
                controlError: nil,
                shouldClearControlError: true,
                logStage: "confirmed",
                logDetail: setting.detail
            )
        case .unsupportedByFirmware:
            let msg = "\(nickname) firmware does not support remote \(setting.label.lowercased()) (0xE0)."
            return StealthAckReduction(
                outcome: .unsupported(msg),
                nextState: clearingField(for: setting, in: currentState),
                controlError: msg,
                shouldClearControlError: false,
                logStage: "unsupported",
                logDetail: "\(setting.detail): 0xE0"
            )
        case .rejected(let code, let reason):
            let msg = "\(nickname) refused \(setting.label) (\(reason))."
            return StealthAckReduction(
                outcome: .refused(msg),
                nextState: currentState,
                controlError: msg,
                shouldClearControlError: false,
                logStage: "refused",
                logDetail: String(format: "%@: 0x%02X (%@)", setting.detail, code, reason)
            )
        case .malformed(let reason):
            let msg = "\(nickname) returned a malformed ACK for \(setting.label): \(reason)"
            return StealthAckReduction(
                outcome: .malformedReply(msg),
                nextState: clearingField(for: setting, in: currentState),
                controlError: msg,
                shouldClearControlError: false,
                logStage: "malformedReply",
                logDetail: reason
            )
        case .unmatched:
            let msg = "\(nickname) returned an unmatched reply for \(setting.label)."
            return StealthAckReduction(
                outcome: .malformedReply(msg),
                nextState: clearingField(for: setting, in: currentState),
                controlError: msg,
                shouldClearControlError: false,
                logStage: "malformedReply",
                logDetail: "unmatched"
            )
        }
    }

    public static func summarizeAuditoriumStealth(
        applied: [DJIStealthSetting],
        targetsCount: Int,
        unsupportedReasons: [String],
        failureReason: String?,
        modelName: String
    ) -> AuditoriumStealthSummary {
        let ledConfirmed = applied.contains(.tallyLED(.off))
        let beepConfirmed = applied.contains(.beepVolume(.muted))
        if applied.count == targetsCount {
            if ledConfirmed && beepConfirmed {
                return AuditoriumStealthSummary(
                    status: .applied(tallyLEDConfirmed: true, beepMutedConfirmed: true),
                    controlError: nil,
                    shouldClearControlError: true
                )
            } else {
                let unverifiedHalf = ledConfirmed ? "system beep mute" : "tally LED"
                let note = "Applied \(applied.map(\.label).joined(separator: ", ")); \(unverifiedHalf) is unverified on \(modelName)."
                return AuditoriumStealthSummary(
                    status: .applied(tallyLEDConfirmed: ledConfirmed, beepMutedConfirmed: beepConfirmed),
                    controlError: note,
                    shouldClearControlError: false
                )
            }
        } else if !applied.isEmpty {
            let reason = failureReason ?? unsupportedReasons.first ?? "Incomplete"
            let done = applied.map(\.label).joined(separator: ", ")
            return AuditoriumStealthSummary(
                status: .partial(applied: applied, failedReason: reason),
                controlError: "Partial stealth (\(done)); \(reason)",
                shouldClearControlError: false
            )
        } else if !unsupportedReasons.isEmpty && failureReason == nil {
            let reason = unsupportedReasons.joined(separator: " ")
            return AuditoriumStealthSummary(
                status: .unsupported(reason),
                controlError: reason,
                shouldClearControlError: false
            )
        } else {
            let reason = failureReason ?? "Stealth command failed."
            return AuditoriumStealthSummary(
                status: .failed(reason),
                controlError: reason,
                shouldClearControlError: false
            )
        }
    }

    // MARK: - Action 6 Voice Control Pre-Show Safety (0x02/0x8E PID 0x000A)

    public struct VoiceControlQueryReduction: Equatable, Sendable {
        public let nextState: DJIVoiceControlState?
        public let controlError: String?
        public let shouldClearControlError: Bool
    }

    public struct VoiceControlGetReduction: Equatable, Sendable {
        public let outcome: DJIVoiceControlOutcome
        public let logStage: String
        public let logDetail: String
    }

    public struct VoiceControlSetAckReduction: Equatable, Sendable {
        public let accepted: Bool
        public let failureOutcome: DJIVoiceControlOutcome?
        public let controlError: String?
        public let logStage: String?
        public let logDetail: String?
    }

    public struct VoiceControlDisableReadbackReduction: Equatable, Sendable {
        public let outcome: DJIVoiceControlOutcome
        public let nextState: DJIVoiceControlState?
        public let controlError: String?
        public let shouldClearControlError: Bool
        public let logStage: String?
        public let logDetail: String?
    }

    public static func checkVoiceControlPreconditions(
        nickname: String,
        isConnected: Bool,
        hasHealthyDatalink: Bool,
        isBusy: Bool,
        recording: RecordingState
    ) -> DJIVoiceControlOutcome? {
        guard isConnected, hasHealthyDatalink else {
            return .skippedDisconnected("\(nickname) is not connected.")
        }
        guard !isBusy else {
            return .skippedBusy("\(nickname) is busy with another command.")
        }
        switch recording {
        case .stopped:
            return nil
        case .recording:
            return .skippedRecording("Stop \(nickname) before accessing Action 6 Voice Control.")
        case .unknown:
            return .skippedRecordingStateUnknown("\(nickname) recording state is unknown; wait for camera status before accessing Action 6 Voice Control.")
        }
    }

    public static func reduceVoiceControlQueryOutcome(
        _ outcome: DJIVoiceControlOutcome,
        currentState: DJIVoiceControlState?
    ) -> VoiceControlQueryReduction {
        switch outcome {
        case .readState(let reported):
            return VoiceControlQueryReduction(
                nextState: reported,
                controlError: nil,
                shouldClearControlError: true
            )
        case .confirmedOff:
            return VoiceControlQueryReduction(
                nextState: currentState,
                controlError: nil,
                shouldClearControlError: true
            )
        case .unsupported, .refused, .malformedReply, .timedOut,
             .notSent, .readbackFailed, .readbackMismatch:
            return VoiceControlQueryReduction(
                nextState: nil,
                controlError: outcome.userMessage,
                shouldClearControlError: false
            )
        case .skippedRecording, .skippedRecordingStateUnknown,
             .skippedDisconnected, .skippedBusy:
            return VoiceControlQueryReduction(
                nextState: currentState,
                controlError: outcome.userMessage,
                shouldClearControlError: false
            )
        }
    }

    public static func reduceVoiceControlGetReply(
        replyFrame: Duml.Frame,
        expectedSeq: UInt16,
        nickname: String
    ) -> VoiceControlGetReduction {
        let decoded = DJIVoiceControlWireCodec.decodeGetReply(replyFrame, expectedSeq: expectedSeq)
        switch decoded {
        case .state(let state):
            return VoiceControlGetReduction(
                outcome: .readState(state),
                logStage: "confirmed",
                logDetail: state.label
            )
        case .unsupportedByFirmware:
            let msg = "\(nickname) firmware does not support Voice Control query (0xE0)."
            return VoiceControlGetReduction(
                outcome: .unsupported(msg),
                logStage: "unsupported",
                logDetail: "0xE0"
            )
        case .rejected(let code, let reason):
            return VoiceControlGetReduction(
                outcome: .refused(code: code, reason: reason),
                logStage: "refused",
                logDetail: String(format: "0x%02X (%@)", code, reason)
            )
        case .malformed(let reason):
            let msg = "\(nickname) returned a malformed Voice Control GET reply: \(reason)"
            return VoiceControlGetReduction(
                outcome: .malformedReply(msg),
                logStage: "malformedReply",
                logDetail: reason
            )
        case .unmatched:
            let msg = "\(nickname) returned an unmatched Voice Control GET reply."
            return VoiceControlGetReduction(
                outcome: .malformedReply(msg),
                logStage: "malformedReply",
                logDetail: "unmatched"
            )
        }
    }

    public static func reduceVoiceControlSetAckReply(
        replyFrame: Duml.Frame,
        expectedSeq: UInt16,
        nickname: String
    ) -> VoiceControlSetAckReduction {
        let ack = DJIVoiceControlWireCodec.decodeSetAckReply(replyFrame, expectedSeq: expectedSeq)
        switch ack {
        case .accepted:
            return VoiceControlSetAckReduction(
                accepted: true,
                failureOutcome: nil,
                controlError: nil,
                logStage: nil,
                logDetail: nil
            )
        case .unsupportedByFirmware:
            let msg = "\(nickname) firmware does not support remote Voice Control disable (0xE0)."
            return VoiceControlSetAckReduction(
                accepted: false,
                failureOutcome: .unsupported(msg),
                controlError: msg,
                logStage: "unsupported",
                logDetail: "0xE0"
            )
        case .rejected(let code, let reason):
            let outcome = DJIVoiceControlOutcome.refused(code: code, reason: reason)
            return VoiceControlSetAckReduction(
                accepted: false,
                failureOutcome: outcome,
                controlError: outcome.userMessage,
                logStage: "refused",
                logDetail: String(format: "0x%02X (%@)", code, reason)
            )
        case .malformed(let reason):
            let msg = "\(nickname) returned a malformed Voice Control SET ACK: \(reason)"
            return VoiceControlSetAckReduction(
                accepted: false,
                failureOutcome: .malformedReply(msg),
                controlError: msg,
                logStage: "malformedReply",
                logDetail: reason
            )
        case .unmatched:
            let msg = "\(nickname) returned an unmatched Voice Control SET reply."
            return VoiceControlSetAckReduction(
                accepted: false,
                failureOutcome: .malformedReply(msg),
                controlError: msg,
                logStage: "malformedReply",
                logDetail: "unmatched"
            )
        }
    }

    public static func reduceVoiceControlDisableReadback(
        _ readback: DJIVoiceControlOutcome
    ) -> VoiceControlDisableReadbackReduction {
        switch readback {
        case .readState(.off):
            return VoiceControlDisableReadbackReduction(
                outcome: .confirmedOff,
                nextState: .off,
                controlError: nil,
                shouldClearControlError: true,
                logStage: "confirmed",
                logDetail: "PID 0x000A verified 00 (Off)"
            )
        case .readState(.on):
            let outcome = DJIVoiceControlOutcome.readbackMismatch(reported: .on)
            return VoiceControlDisableReadbackReduction(
                outcome: outcome,
                nextState: .on,
                controlError: outcome.userMessage,
                shouldClearControlError: false,
                logStage: "readbackMismatch",
                logDetail: "readback reported 01 (On)"
            )
        case .unsupported(let reason):
            let msg = "Voice Control readback unsupported: \(reason)"
            return VoiceControlDisableReadbackReduction(
                outcome: .readbackFailed(msg),
                nextState: nil,
                controlError: msg,
                shouldClearControlError: false,
                logStage: nil,
                logDetail: nil
            )
        case .refused(let code, let reason):
            let msg = String(format: "Voice Control readback refused (0x%02X: %@).", code, reason)
            return VoiceControlDisableReadbackReduction(
                outcome: .readbackFailed(msg),
                nextState: nil,
                controlError: msg,
                shouldClearControlError: false,
                logStage: nil,
                logDetail: nil
            )
        case .malformedReply(let reason):
            let msg = "Voice Control readback malformed: \(reason)"
            return VoiceControlDisableReadbackReduction(
                outcome: .readbackFailed(msg),
                nextState: nil,
                controlError: msg,
                shouldClearControlError: false,
                logStage: nil,
                logDetail: nil
            )
        case .timedOut:
            let msg = "Voice Control SET was acknowledged, but GET readback timed out."
            return VoiceControlDisableReadbackReduction(
                outcome: .readbackFailed(msg),
                nextState: nil,
                controlError: msg,
                shouldClearControlError: false,
                logStage: nil,
                logDetail: nil
            )
        case .notSent(let reason), .readbackFailed(let reason):
            return VoiceControlDisableReadbackReduction(
                outcome: .readbackFailed(reason),
                nextState: nil,
                controlError: reason,
                shouldClearControlError: false,
                logStage: nil,
                logDetail: nil
            )
        case .confirmedOff, .readbackMismatch, .skippedRecording,
             .skippedRecordingStateUnknown, .skippedDisconnected, .skippedBusy:
            let msg = readback.userMessage ?? "Voice Control readback failed."
            return VoiceControlDisableReadbackReduction(
                outcome: .readbackFailed(msg),
                nextState: nil,
                controlError: msg,
                shouldClearControlError: false,
                logStage: nil,
                logDetail: nil
            )
        }
    }
}
