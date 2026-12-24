import Foundation
import OpenCineCore
import OpenCineDJI

// MARK: - Auditorium Stealth Mode & Action 6 Voice Control Pre-Show Safety

extension DJIStationSession {
    /// Sets camera-body Tally LED state (`Off` / `On`) over verified DJI DUML bytes.
    /// Strictly pre-roll only (`telemetry.recording == .stopped`); never emits unverified bytes.
    @discardableResult
    public func setTallyLED(_ state: DJITallyLEDState) async -> DJIStealthOutcome {
        await applyStealthSetting(.tallyLED(state))
    }

    /// Sets camera-body system beep / prompt volume over verified DJI DUML bytes.
    /// Strictly pre-roll only (`telemetry.recording == .stopped`); never emits unverified bytes.
    @discardableResult
    public func setBeepVolume(_ state: DJIBeepVolumeState) async -> DJIStealthOutcome {
        await applyStealthSetting(.beepVolume(state))
    }

    /// Applies one stealth setting with strict capability gating, pre-roll safety, command
    /// serialization, and positive `0x00` ACK verification before confirming `stealthState`.
    @discardableResult
    public func applyStealthSetting(_ setting: DJIStealthSetting) async -> DJIStealthOutcome {
        let capability = stealthCapability
        guard capability.isSupportedBody,
              let command = capability.wireProfile.setCommand(for: setting)
        else {
            let reason = capability.statusExplanation
            recordControlError(reason)
            return .unsupported(reason)
        }
        if let blocked = checkStealthPreconditions() {
            recordControlError(blocked.userMessage)
            return blocked
        }

        let startGen = currentGeneration
        beginControlExecution(holdsRecordingLock: true)
        defer { endControlExecution(holdsRecordingLock: true) }

        return await executeVerifiedStealthCommand(
            setting: setting,
            command: command,
            expectedGeneration: startGen
        )
    }

    /// Applies Auditorium Stealth Mode (Tally LED Off + System Beeps Muted) to this camera if
    /// connected, idle, confirmed stopped, and backed by verified DUML wire bytes.
    /// Never stops recording, never interferes with active capture, and reports partial/unsupported
    /// outcomes honestly.
    @discardableResult
    public func applyAuditoriumStealthMode() async -> DJIStealthCameraResult {
        let capability = stealthCapability
        guard capability.isSupportedBody, capability.supportsAuditoriumStealth else {
            return DJIStealthCameraResult(
                cameraID: cameraID,
                nickname: camera.nickname,
                modelName: camera.modelName,
                status: .unsupported(capability.statusExplanation)
            )
        }

        if let blocked = checkStealthPreconditions() {
            return DJIStealthCameraResult(
                cameraID: cameraID,
                nickname: camera.nickname,
                modelName: camera.modelName,
                status: DJIStealthAndVoice.cameraResultStatus(forBlocked: blocked)
            )
        }

        let targets = DJIStealthAndVoice.auditoriumStealthTargets(from: capability)
        guard !targets.isEmpty else {
            return DJIStealthCameraResult(
                cameraID: cameraID,
                nickname: camera.nickname,
                modelName: camera.modelName,
                status: .unsupported(capability.statusExplanation)
            )
        }

        let startGen = currentGeneration
        beginControlExecution(holdsRecordingLock: true)
        defer { endControlExecution(holdsRecordingLock: true) }

        var applied: [DJIStealthSetting] = []
        var unsupportedReasons: [String] = []
        var failureReason: String?

        for (index, item) in targets.enumerated() {
            if index > 0 {
                // Re-verify link generation and pre-roll stopped state before the second write
                // in case the operator pressed the physical REC button between packets.
                guard currentGeneration == startGen, hasHealthyDatalinkForControls else {
                    failureReason = "Connection changed during Auditorium Stealth."
                    break
                }
                guard telemetry.recording.isConfirmedStopped else {
                    failureReason = telemetry.recording.isConfirmedRecording
                        ? "Recording started before all stealth settings completed."
                        : "Recording state became unknown before all stealth settings completed."
                    break
                }
            }

            let outcome = await executeVerifiedStealthCommand(
                setting: item.setting,
                command: item.command,
                expectedGeneration: startGen
            )
            switch outcome {
            case .confirmed(let confirmedSetting):
                applied.append(confirmedSetting)
            case .unsupported(let reason):
                unsupportedReasons.append(reason)
            default:
                failureReason = outcome.userMessage ?? "Command failed."
            }
            if failureReason != nil {
                break
            }
        }

        let summary = DJIStealthAndVoice.summarizeAuditoriumStealth(
            applied: applied,
            targetsCount: targets.count,
            unsupportedReasons: unsupportedReasons,
            failureReason: failureReason,
            modelName: camera.modelName
        )
        if currentGeneration == startGen {
            if summary.shouldClearControlError {
                clearControlError()
            } else if let error = summary.controlError {
                recordControlError(error)
            }
        }

        return DJIStealthCameraResult(
            cameraID: cameraID,
            nickname: camera.nickname,
            modelName: camera.modelName,
            status: summary.status
        )
    }

    private func checkStealthPreconditions() -> DJIStealthOutcome? {
        DJIStealthAndVoice.checkStealthPreconditions(
            nickname: camera.nickname,
            isConnected: linkStatus.isConnected,
            hasHealthyDatalink: hasHealthyDatalinkForControls,
            isBusy: isCommandInFlight || isControlCommandInFlight || isTestingCapabilities || isMediaBrowseHoldingCamera,
            recording: telemetry.recording
        )
    }

    private func executeVerifiedStealthCommand(
        setting: DJIStealthSetting,
        command: DJIStealthWireCommand,
        expectedGeneration startGen: Int
    ) async -> DJIStealthOutcome {
        guard let frame = command.makeSetFrame() else {
            let msg = "Malformed stealth wire specification for \(setting.label)."
            recordControlError(msg)
            return .notSent(msg)
        }
        let startedAt = controlNow()
        let waitOutcome = await sendRawSettingFrameAndAwaitReply(
            frame,
            expectedGeneration: startGen,
            timeout: controlReplyTimeout
        )

        let replyFrame: Duml.Frame
        let seq: UInt16
        switch waitOutcome {
        case .notSent:
            let msg = "Unable to send \(setting.commandName) to \(camera.nickname)."
            if currentGeneration == startGen { recordControlError(msg) }
            appendControlLog(command: setting.commandName, stage: "notSent", startedAt: startedAt, detail: setting.detail)
            return .notSent(msg)
        case .connectionChanged:
            appendControlLog(command: setting.commandName, stage: "notSent", startedAt: startedAt, detail: "connection changed")
            return .notSent("Connection changed before \(setting.label) completed.")
        case .timedOut:
            clearConfirmedStealthField(for: setting)
            appendControlLog(command: setting.commandName, stage: "timedOut", startedAt: startedAt, detail: setting.detail)
            recordControlError(DJIStealthOutcome.timedOut.userMessage)
            return .timedOut
        case .cancelled:
            clearConfirmedStealthField(for: setting)
            appendControlLog(command: setting.commandName, stage: "timedOut", startedAt: startedAt, detail: "cancelled")
            return .timedOut
        case .replied(let frame, let sentSeq):
            replyFrame = frame
            seq = sentSeq
        }

        let reduction = DJIStealthAndVoice.reduceStealthAckReply(
            replyFrame: replyFrame,
            command: command,
            expectedSeq: seq,
            setting: setting,
            nickname: camera.nickname,
            currentState: stealthState
        )
        setStealthState(reduction.nextState)
        if reduction.shouldClearControlError {
            clearControlError()
        } else if let error = reduction.controlError {
            recordControlError(error)
        }
        appendControlLog(
            command: setting.commandName,
            stage: reduction.logStage,
            startedAt: startedAt,
            detail: reduction.logDetail
        )
        return reduction.outcome
    }

    private func clearConfirmedStealthField(for setting: DJIStealthSetting) {
        setStealthState(DJIStealthAndVoice.clearingField(for: setting, in: stealthState))
    }

    // MARK: - Action 6 Voice Control Pre-Show Safety (0x02/0x8E PID 0x000A)

    /// Queries Action 6 (`0x0018`) Voice Control state (`00 01 0A 00`) while strictly stopped.
    /// Never transmits to non-Action-6 bodies or when recording state is `.recording` or `.unknown`.
    @discardableResult
    public func queryVoiceControlState() async -> DJIVoiceControlOutcome {
        let capability = voiceControlCapability
        guard capability.isSupported else {
            recordControlError(capability.statusExplanation)
            return .unsupported(capability.statusExplanation)
        }
        if let blocked = checkVoiceControlPreconditions() {
            recordControlError(blocked.userMessage)
            return blocked
        }

        let startGen = currentGeneration
        let startedAt = controlNow()
        beginControlExecution(holdsRecordingLock: false)
        defer { endControlExecution(holdsRecordingLock: false) }

        let outcome = await executeVoiceControlGet(
            expectedGeneration: startGen,
            commandName: "getVoiceControl",
            startedAt: startedAt
        )
        if currentGeneration == startGen {
            let reduction = DJIStealthAndVoice.reduceVoiceControlQueryOutcome(
                outcome,
                currentState: voiceControlState
            )
            setVoiceControlState(reduction.nextState)
            if reduction.shouldClearControlError {
                clearControlError()
            } else {
                recordControlError(reduction.controlError)
            }
        }
        return outcome
    }

    /// Disables Action 6 (`0x0018`) Voice Control (`01 01 0A 00 01 00`) with strict single-byte
    /// `0x00` ACK verification followed by a mandatory GET readback (`00 01 0A 00` -> `00`).
    ///
    /// Hard safety guarantees:
    /// - Strictly gated to Osmo Action 6 (`0x0018`) only.
    /// - Strictly pre-roll only (`telemetry.recording == .stopped` + connected + healthy datalink).
    /// - Never sends when `.recording` or `.unknown`.
    /// - Holds the session command lock across both SET and GET readback.
    /// - Confirms `voiceControlState = .off` ONLY after both strict `[0x00]` SET ACK and GET `00` readback.
    @discardableResult
    public func disableVoiceControl() async -> DJIVoiceControlOutcome {
        let capability = voiceControlCapability
        guard capability.isSupported else {
            recordControlError(capability.statusExplanation)
            return .unsupported(capability.statusExplanation)
        }
        if let blocked = checkVoiceControlPreconditions() {
            recordControlError(blocked.userMessage)
            return blocked
        }

        let startGen = currentGeneration
        let startedAt = controlNow()
        beginControlExecution(holdsRecordingLock: true)
        defer { endControlExecution(holdsRecordingLock: true) }

        // Step 1: Transmit SET PID 0x000A = 00 (`01 01 0A 00 01 00`) and verify strict 1-byte `[0x00]` ACK.
        let setFrame = DJIVoiceControlWireCodec.encodeDisableFrame()
        let setReply = await sendVoiceControlFrameAndAwaitReply(
            setFrame,
            expectedGeneration: startGen
        )
        switch setReply {
        case .notSent(let reason):
            if currentGeneration == startGen {
                setVoiceControlState(nil)
                recordControlError(reason)
            }
            appendControlLog(command: "disableVoiceControl", stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        case .timedOut:
            if currentGeneration == startGen {
                setVoiceControlState(nil)
                recordControlError(DJIVoiceControlOutcome.timedOut.userMessage)
            }
            appendControlLog(command: "disableVoiceControl", stage: "timedOut", startedAt: startedAt, detail: "SET PID 0x000A")
            return .timedOut
        case .replied(let replyFrame, let seq):
            guard currentGeneration == startGen else {
                return .notSent("Connection changed before Voice Control disable completed.")
            }
            let ack = DJIStealthAndVoice.reduceVoiceControlSetAckReply(
                replyFrame: replyFrame,
                expectedSeq: seq,
                nickname: camera.nickname
            )
            if !ack.accepted, let failure = ack.failureOutcome {
                setVoiceControlState(nil)
                recordControlError(ack.controlError)
                if let stage = ack.logStage {
                    appendControlLog(command: "disableVoiceControl", stage: stage, startedAt: startedAt, detail: ack.logDetail)
                }
                return failure
            }
        }

        // Step 2: Re-verify link health and `.stopped` recording state before transmitting GET readback.
        guard currentGeneration == startGen, hasHealthyDatalinkForControls else {
            if currentGeneration == startGen {
                setVoiceControlState(nil)
                recordControlError("Connection changed before Voice Control readback completed.")
            }
            appendControlLog(command: "disableVoiceControl", stage: "readbackFailed", startedAt: startedAt, detail: "link changed")
            return .readbackFailed("Connection changed before Voice Control readback completed.")
        }
        guard telemetry.recording.isConfirmedStopped else {
            setVoiceControlState(nil)
            let reason = telemetry.recording.isConfirmedRecording
                ? "Recording started before Voice Control readback could verify Off."
                : "Recording state became unknown before Voice Control readback could verify Off."
            recordControlError(reason)
            appendControlLog(command: "disableVoiceControl", stage: "readbackFailed", startedAt: startedAt, detail: reason)
            return .readbackFailed(reason)
        }

        // Step 3: Mandatory GET PID 0x000A (`00 01 0A 00`) readback verification.
        let readback = await executeVoiceControlGet(
            expectedGeneration: startGen,
            commandName: "disableVoiceControl.readback",
            startedAt: startedAt
        )
        guard currentGeneration == startGen else {
            return .readbackFailed("Connection changed before Voice Control readback completed.")
        }
        let reduction = DJIStealthAndVoice.reduceVoiceControlDisableReadback(readback)
        setVoiceControlState(reduction.nextState)
        if reduction.shouldClearControlError {
            clearControlError()
        } else {
            recordControlError(reduction.controlError)
        }
        if let stage = reduction.logStage {
            appendControlLog(command: "disableVoiceControl", stage: stage, startedAt: startedAt, detail: reduction.logDetail)
        }
        return reduction.outcome
    }

    private enum VoiceControlFrameWaitResult {
        case replied(frame: Duml.Frame, seq: UInt16)
        case timedOut
        case notSent(String)
    }

    private func checkVoiceControlPreconditions() -> DJIVoiceControlOutcome? {
        DJIStealthAndVoice.checkVoiceControlPreconditions(
            nickname: camera.nickname,
            isConnected: linkStatus.isConnected,
            hasHealthyDatalink: hasHealthyDatalinkForControls,
            isBusy: isCommandInFlight || isControlCommandInFlight || isTestingCapabilities,
            recording: telemetry.recording
        )
    }

    private func executeVoiceControlGet(
        expectedGeneration startGen: Int,
        commandName: String,
        startedAt: MonotonicInstant
    ) async -> DJIVoiceControlOutcome {
        let getFrame = DJIVoiceControlWireCodec.encodeGetFrame()
        let waitResult = await sendVoiceControlFrameAndAwaitReply(
            getFrame,
            expectedGeneration: startGen
        )
        switch waitResult {
        case .notSent(let reason):
            appendControlLog(command: commandName, stage: "notSent", startedAt: startedAt, detail: reason)
            return .notSent(reason)
        case .timedOut:
            appendControlLog(command: commandName, stage: "timedOut", startedAt: startedAt, detail: "GET PID 0x000A")
            return .timedOut
        case .replied(let replyFrame, let seq):
            guard currentGeneration == startGen else {
                return .notSent("Connection changed before Voice Control query completed.")
            }
            let reduction = DJIStealthAndVoice.reduceVoiceControlGetReply(
                replyFrame: replyFrame,
                expectedSeq: seq,
                nickname: camera.nickname
            )
            appendControlLog(command: commandName, stage: reduction.logStage, startedAt: startedAt, detail: reduction.logDetail)
            return reduction.outcome
        }
    }

    private func sendVoiceControlFrameAndAwaitReply(
        _ frame: Duml.Frame,
        expectedGeneration startGen: Int
    ) async -> VoiceControlFrameWaitResult {
        let waitOutcome = await sendRawSettingFrameAndAwaitReply(
            frame,
            expectedGeneration: startGen,
            timeout: controlReplyTimeout
        )
        switch waitOutcome {
        case .notSent:
            return .notSent("Unable to send Voice Control frame to \(camera.nickname).")
        case .connectionChanged:
            return .notSent("Connection changed before Voice Control reply arrived.")
        case .timedOut, .cancelled:
            return .timedOut
        case .replied(let replyFrame, let seq):
            return .replied(frame: replyFrame, seq: seq)
        }
    }
}
