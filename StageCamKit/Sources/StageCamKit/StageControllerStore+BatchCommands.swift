import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

extension StageControllerStore {
    /// Evaluates whether the iPad's active Wi-Fi IPv4 `/24` subnet matches saved cameras' last-known
    /// show subnet. Advisory only — clears automatically once any camera connects on the active router.
    public var showSubnetAudit: ShowSubnetAudit {
        ShowSubnetAudit.evaluate(
            localStationIP: localStationIP,
            cameras: allOrderedSessions.map {
                let status = $0.presentation.rosterStatus
                return SubnetCameraHost(
                    lastKnownHost: status.lastKnownHost,
                    isConnected: status.isConnected
                )
            }
        )
    }

    /// Evaluates frame rate consistency across all connected cameras, respecting global and
    /// per-camera intentional overrides. Advisory only — never blocks recording.
    public var frameRateAudit: FrameRateAudit {
        let samples = allOrderedSessions.map { session in
            let status = session.presentation.rosterStatus
            return FrameRateCameraSample(
                cameraID: session.cameraID,
                nickname: status.nickname,
                fps: status.frameRate,
                isConnected: status.isConnected,
                isOverrideAllowed: status.allowMixedFrameRateOverride
            )
        }
        return FrameRateAudit.evaluate(
            samples: samples,
            globalOverrideEnabled: kit.preferences.allowMixedFrameRates
        )
    }

    /// Toggles the show-level intentional mixed frame-rate override and persists to `ShowKit`.
    @discardableResult
    public func setGlobalMixedFrameRateOverride(_ allow: Bool) -> Bool {
        let ok = updatePreferences { prefs in
            prefs.allowMixedFrameRates = allow
        }
        if ok {
            activityLog.append("fps", "globalMixedFPSOverride=\(allow)", severity: .info)
        }
        return ok
    }

    /// Toggles a per-camera intentional mixed frame-rate override (e.g., slow-mo B-cam) and persists.
    @discardableResult
    public func setCameraMixedFrameRateOverride(_ id: UUID, allow: Bool) -> Bool {
        guard let updated = mutateCamera(id, { camera in
            camera.allowMixedFrameRateOverride = allow
            return true
        }) else {
            return false
        }
        activityLog.append("fps", "cameraOverride \(updated.nickname)=\(allow)", severity: .info)
        return true
    }

    /// Clears both the global and all per-camera mixed frame-rate overrides.
    @discardableResult
    public func resetAllMixedFrameRateOverrides() -> Bool {
        let previousKit = kit
        kit.preferences.allowMixedFrameRates = false
        for idx in kit.cameras.indices {
            kit.cameras[idx].allowMixedFrameRateOverride = false
        }
        guard persistKit() else {
            kit = previousKit
            return false
        }
        for cam in kit.cameras {
            sessions[cam.id]?.applyMetadataUpdate(cam)
            phoneSessions[cam.id]?.applyMetadataUpdate(cam)
        }
        activityLog.append("fps", "resetAllMixedFPSOverrides", severity: .info)
        return true
    }

    private enum IdleBatchEligibility {
        case eligible
        case skip(reason: String?)
    }

    private func idleSafetySkipReason(for session: ManagedCameraSession) -> String? {
        guard !session.isCommandInFlight
            && !session.isTestingCapabilities
            && !isRestoringCamera(session.cameraID)
        else {
            return "busy"
        }
        guard session.telemetry.recording.isConfirmedStopped else {
            return session.telemetry.recording.isConfirmedRecording ? "recording" : "state unknown"
        }
        return nil
    }

    /// Unified concurrent batch runner for idle pre-roll setting pushes (`alignIdleCamerasToFrameRate`
    /// and `applyPresetToAllIdle`) with identical ACK/readback aggregation, summary formatting,
    /// activity logging, and banner/toast routing.
    private func runIdlePresetBatch(
        presetName: String,
        logCategory: String,
        classify: (ManagedCameraSession) -> IdleBatchEligibility,
        execute: @escaping @MainActor (ManagedCameraSession) async -> DJIStationSession.DJISettingWriteOutcome
    ) async -> PresetBatchResult {
        var eligible: [ManagedCameraSession] = []
        var skipped: [String] = []
        for session in allOrderedSessions {
            switch classify(session) {
            case .eligible:
                eligible.append(session)
            case .skip(let reason):
                if let reason {
                    skipped.append("\(session.camera.nickname): \(reason)")
                }
            }
        }

        let tasks = eligible.map { managed in
            Task { @MainActor () -> (String, DJIStationSession.DJISettingWriteOutcome) in
                let outcome = await execute(managed)
                return (managed.camera.nickname, outcome)
            }
        }
        var applied: [String] = []
        var pendingReadback: [String] = []
        for task in tasks {
            let (name, outcome) = await task.value
            switch outcome {
            case .confirmed:
                applied.append(name)
            case .acceptedAwaitingReadback:
                pendingReadback.append(name)
            case .rejected(let reason):
                skipped.append("\(name): \(reason)")
            }
        }

        let result = PresetBatchResult(
            presetName: presetName,
            appliedCameraNames: applied,
            pendingReadbackCameraNames: pendingReadback,
            skippedReasons: skipped
        )
        lastPresetSummary = result.summary
        lastPresetOutcomeSucceeded = result.skippedReasons.isEmpty
            && !result.appliedCameraNames.isEmpty
            && result.pendingReadbackCameraNames.isEmpty
        let entryID = UUID()
        if !lastPresetOutcomeSucceeded {
            notifications.markEntryHandledByDedicatedBanner(entryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            logCategory,
            result.summary,
            severity: lastPresetOutcomeSucceeded ? .info : .warning,
            id: entryID
        )
        if lastPresetOutcomeSucceeded {
            notifications.post(
                category: logCategory,
                message: result.summary,
                severity: .info,
                logToStore: false
            )
        }
        return result
    }

    /// One-tap pre-roll alignment: updates ONLY frame rate while preserving each camera's current
    /// resolution and color profile. Touches only connected, confirmed-stopped, idle cameras whose
    /// known reported FPS differs from `targetFPS` and that do not have a per-camera override.
    @discardableResult
    public func alignIdleCamerasToFrameRate(_ targetFPS: PresetFrameRate) async -> PresetBatchResult {
        await runIdlePresetBatch(
            presetName: "Align \(targetFPS.label)",
            logCategory: "fps",
            classify: { session in
                guard session.linkStatus.isConnected else { return .skip(reason: nil) }
                if session.camera.allowMixedFrameRateOverride {
                    return .skip(reason: "override")
                }
                guard let currentFPS = session.telemetry.frameRate else {
                    return .skip(reason: "FPS unknown")
                }
                if abs(currentFPS - Double(targetFPS.rawValue)) <= FrameRateAudit.matchTolerance {
                    return .skip(reason: nil)
                }
                if let safetySkip = idleSafetySkipReason(for: session) {
                    return .skip(reason: safetySkip)
                }
                return .eligible
            },
            execute: { managed in
                switch managed {
                case .dji(let s):
                    return await s.setFrameRateOutcome(targetFPS)
                case .phone(let s):
                    let ok = await s.setFrameRate(targetFPS)
                    return ok ? .confirmed : .rejected(s.lastError ?? "rejected")
                }
            }
        )
    }

    /// Pushes a pre-roll camera preset concurrently to every connected, confirmed-stopped, idle
    /// camera and waits for camera ACK replies. Cameras that are recording, busy, offline, or in
    /// unknown state are skipped safely.
    @discardableResult
    public func applyPresetToAllIdle(_ preset: CameraPreset) async -> PresetBatchResult {
        await runIdlePresetBatch(
            presetName: preset.name,
            logCategory: "preset",
            classify: { session in
                guard session.linkStatus.isConnected else { return .skip(reason: "offline") }
                if let safetySkip = idleSafetySkipReason(for: session) {
                    return .skip(reason: safetySkip)
                }
                return .eligible
            },
            execute: { managed in
                switch managed {
                case .dji(let s):
                    return await s.applyPresetOutcome(preset)
                case .phone(let s):
                    let ok = await s.applyPreset(preset)
                    return ok ? .confirmed : .rejected(s.lastError ?? "rejected")
                }
            }
        )
    }

    public func dismissPresetSummary() {
        lastPresetSummary = nil
        lastPresetOutcomeSucceeded = true
    }

    public func dismissStealthSummary() {
        lastStealthSummary = nil
    }

    public func dismissVenueAudioPresetResult() {
        lastVenueAudioPresetResult = nil
    }

    /// Applies ONLY verified DJI pre-roll audio DSP settings (`setAudioChannel`, `setVocalBoost`,
    /// `setWindNoiseReduction`, `setDirectionalAudio`) from `preset` to idle connected DJI cameras
    /// with mandatory readback confirmation.
    ///
    /// Hard recording-safety invariant: refuses the entire batch before sending any wire packet if
    /// ANY connected camera in the kit is recording or in unknown recording state, or while a group
    /// recording command is in flight. Never transmits unverified dB gain wire bytes.
    @discardableResult
    public func applyVenueAudioPreset(_ preset: VenueAudioPreset) async -> VenueAudioPresetApplyResult {
        let displayName = VenueAudioPreset.sanitizedName(preset.name).isEmpty
            ? "Sound Check Audio"
            : VenueAudioPreset.sanitizedName(preset.name)

        guard !isApplyingVenueAudioPreset else {
            return VenueAudioPresetApplyResult(
                presetName: displayName,
                refusedReason: "Another venue audio preset apply is already in progress."
            )
        }

        guard preset.hasVerifiedDSPSettings else {
            let result = VenueAudioPresetApplyResult(
                presetName: displayName,
                refusedReason: "\"\(displayName)\" contains manual gain notes only — no DJI audio DSP controls to push."
            )
            lastVenueAudioPresetResult = result
            return result
        }

        // Hard recording-safety invariant: if a group command is active or ANY connected camera
        // is recording or in unknown recording state, refuse the entire batch immediately.
        if let safetyBlock = kitWidePreRollAudioSafetyBlockReason(presetDisplayName: displayName) {
            let result = VenueAudioPresetApplyResult(
                presetName: displayName,
                refusedReason: safetyBlock
            )
            lastVenueAudioPresetResult = result
            activityLog.append("audioPreset", safetyBlock, severity: .warning)
            return result
        }

        isApplyingVenueAudioPreset = true
        defer { isApplyingVenueAudioPreset = false }

        var eligible: [DJIStationSession] = []
        var outcomesByID: [UUID: VenueAudioCameraApplyOutcome] = [:]

        for managed in allOrderedSessions {
            switch managed {
            case .phone(let phoneSession):
                let reason = phoneSession.linkStatus.isConnected
                    ? "iPhone Camera Node — adjust audio gain on-device"
                    : "Offline"
                outcomesByID[phoneSession.cameraID] = VenueAudioCameraApplyOutcome(
                    cameraID: phoneSession.cameraID,
                    nickname: phoneSession.camera.nickname,
                    status: .skipped(reason: reason)
                )
            case .dji(let djiSession):
                guard djiSession.linkStatus.isConnected else {
                    outcomesByID[djiSession.cameraID] = VenueAudioCameraApplyOutcome(
                        cameraID: djiSession.cameraID,
                        nickname: djiSession.camera.nickname,
                        status: .skipped(reason: "Offline")
                    )
                    continue
                }
                guard !djiSession.isCommandInFlight,
                      !djiSession.isControlCommandInFlight,
                      !djiSession.isTestingCapabilities,
                      !djiSession.isMediaBrowseHoldingCamera,
                      !isRestoringCamera(djiSession.cameraID)
                else {
                    outcomesByID[djiSession.cameraID] = VenueAudioCameraApplyOutcome(
                        cameraID: djiSession.cameraID,
                        nickname: djiSession.camera.nickname,
                        status: .skipped(reason: "Camera busy")
                    )
                    continue
                }
                guard djiSession.controls.capabilities.hasAudioControls else {
                    outcomesByID[djiSession.cameraID] = VenueAudioCameraApplyOutcome(
                        cameraID: djiSession.cameraID,
                        nickname: djiSession.camera.nickname,
                        status: .skipped(reason: "\(djiSession.camera.modelName) has no verified DJI audio DSP controls")
                    )
                    continue
                }
                eligible.append(djiSession)
            }
        }

        let tasks = eligible.map { session in
            Task { @MainActor () -> VenueAudioCameraApplyOutcome in
                let status = await self.applyVerifiedAudioDSP(preset, presetDisplayName: displayName, to: session)
                return VenueAudioCameraApplyOutcome(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    status: status
                )
            }
        }
        for task in tasks {
            let outcome = await task.value
            outcomesByID[outcome.cameraID] = outcome
        }

        let orderedOutcomes = allOrderedSessions.compactMap { outcomesByID[$0.cameraID] }
        let result = VenueAudioPresetApplyResult(
            presetName: displayName,
            refusedReason: nil,
            outcomes: orderedOutcomes
        )
        lastVenueAudioPresetResult = result

        let entryID = UUID()
        if !result.isFullConfirmedSuccess {
            notifications.markEntryHandledByDedicatedBanner(entryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "audioPreset",
            result.summary,
            severity: result.isFullConfirmedSuccess ? .info : .warning,
            id: entryID
        )
        if result.isFullConfirmedSuccess {
            notifications.post(
                category: "audioPreset",
                message: result.summary,
                severity: .info,
                logToStore: false
            )
        }
        return result
    }

    private func kitWidePreRollAudioSafetyBlockReason(presetDisplayName: String) -> String? {
        if isGroupCommandInFlight || activeRecordingPreparationCount > 0 {
            return "Refused \(presetDisplayName): wait for the active group recording command to finish before applying audio settings."
        }
        var recordingNames: [String] = []
        var unknownNames: [String] = []
        for managed in allOrderedSessions where managed.linkStatus.isConnected {
            if managed.telemetry.recording.isConfirmedRecording {
                recordingNames.append(managed.camera.nickname)
            } else if !managed.telemetry.recording.isConfirmedStopped {
                unknownNames.append(managed.camera.nickname)
            }
        }
        if !recordingNames.isEmpty || !unknownNames.isEmpty {
            var blocks: [String] = []
            if !recordingNames.isEmpty {
                blocks.append("recording: \(recordingNames.joined(separator: ", "))")
            }
            if !unknownNames.isEmpty {
                blocks.append("state unknown: \(unknownNames.joined(separator: ", "))")
            }
            return "Refused \(presetDisplayName): all connected cameras must be confirmed stopped (\(blocks.joined(separator: "; ")))."
        }
        return nil
    }

    private func applyVerifiedAudioDSP(
        _ preset: VenueAudioPreset,
        presetDisplayName: String,
        to session: DJIStationSession
    ) async -> VenueAudioCameraApplyStatus {
        let caps = session.controls.capabilities

        var expectedChannel: AudioChannel?
        var channelConfirmedDuringWrite = false
        var channelRevAfterWrite: UInt64 = 0

        var expectedVocal: VocalBoost?
        var vocalConfirmedDuringWrite = false
        var vocalRevAfterWrite: UInt64 = 0

        var expectedWind: WindNoiseReduction?
        var expectedDirectional: DirectionalAudio?
        var dspConfirmedDuringWrite = false
        var dspRevAfterWrite: UInt64 = 0

        var appliedControls: [String] = []
        var notes: [String] = []

        func verifyKitAndCameraSafety() -> String? {
            if let kitBlock = kitWidePreRollAudioSafetyBlockReason(presetDisplayName: presetDisplayName) {
                return kitBlock
            }
            guard session.linkStatus.isConnected else {
                return "\(session.camera.nickname) disconnected before audio settings finished."
            }
            guard session.telemetry.recording.isConfirmedStopped else {
                return "\(session.camera.nickname) recording state changed; stopped applying audio settings."
            }
            return nil
        }

        if let channel = preset.audioChannel {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsAudioChannel {
                let outcome = await session.controls.setAudioChannel(channel.djiValue)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Audio Channel write failed.")
                }
                expectedChannel = channel.djiValue
                channelConfirmedDuringWrite = (outcome == .confirmed)
                channelRevAfterWrite = session.readbackRevisions.audioChannel
                appliedControls.append(channel.label)
            } else {
                notes.append("Audio Channel unsupported on \(session.camera.modelName)")
            }
        }

        if let vocalBoost = preset.vocalBoostEnabled {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsVocalBoost {
                let target: VocalBoost = vocalBoost ? .on : .off
                let outcome = await session.controls.setVocalBoost(target)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Vocal Boost write failed.")
                }
                expectedVocal = target
                vocalConfirmedDuringWrite = (outcome == .confirmed)
                vocalRevAfterWrite = session.readbackRevisions.vocalBoost
                appliedControls.append("Vocal \(vocalBoost ? "On" : "Off")")
            } else {
                notes.append("Vocal Boost unsupported on \(session.camera.modelName)")
            }
        }

        // DJI couples Wind NR and Directional Mic into byte @2 of the 0x02/0x9F Audio DSP blob:
        // Wind NR Off clears directional patterns; Directional patterns require Wind NR On.
        // Capture `dspRevAfterWrite` AFTER the write finishes because `patchAndWriteAudioDSP`
        // performs a pre-write 0x02/0xA0 GET that increments `readbackRevisions.audioDsp`.
        if preset.windNoiseReductionEnabled == false {
            if preset.directionalAudio != nil {
                notes.append("Directional Mic omitted because Wind NR Off takes precedence on DJI DSP")
            }
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsWindNoiseReduction {
                let outcome = await session.controls.setWindNoiseReduction(.off)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Wind NR Off write failed.")
                }
                expectedWind = .off
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Wind NR Off")
            } else {
                notes.append("Wind NR unsupported on \(session.camera.modelName)")
            }
        } else if let directional = preset.directionalAudio {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsDirectionalAudio || session.controlState.directionalAudio != nil {
                let outcome = await session.controls.setDirectionalAudio(directional.djiValue)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Directional Mic write failed.")
                }
                expectedDirectional = directional.djiValue
                expectedWind = .on
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Mic \(directional.label)")
            } else if preset.windNoiseReductionEnabled == true, caps.supportsWindNoiseReduction {
                notes.append("Directional Mic unsupported on \(session.camera.modelName); applied Wind NR On")
                let outcome = await session.controls.setWindNoiseReduction(.on)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Wind NR On write failed.")
                }
                expectedWind = .on
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Wind NR On")
            } else {
                notes.append("Directional Mic unsupported on \(session.camera.modelName)")
            }
        } else if preset.windNoiseReductionEnabled == true {
            if let abort = verifyKitAndCameraSafety() { return .failed(reason: abort) }
            if caps.supportsWindNoiseReduction {
                let outcome = await session.controls.setWindNoiseReduction(.on)
                guard outcome.isSuccess else {
                    return .failed(reason: outcome.userMessage ?? "Wind NR On write failed.")
                }
                expectedWind = .on
                dspConfirmedDuringWrite = (outcome == .confirmed)
                dspRevAfterWrite = session.readbackRevisions.audioDsp
                appliedControls.append("Wind NR On")
            } else {
                notes.append("Wind NR unsupported on \(session.camera.modelName)")
            }
        }

        guard !appliedControls.isEmpty else {
            return .skipped(reason: notes.first ?? "No supported audio DSP controls on \(session.camera.modelName).")
        }

        // Mandatory post-write readback confirmation pass via read-only GET probes.
        await session.controls.refreshState()

        var allConfirmed = true
        var mismatches: [String] = []

        if let expectedChannel {
            let fresh = channelConfirmedDuringWrite || session.readbackRevisions.audioChannel != channelRevAfterWrite
            if fresh && session.controlState.audioChannel == expectedChannel {
                // confirmed
            } else if fresh, let actual = session.controlState.audioChannel {
                mismatches.append("Audio Channel read back \(actual.label) (expected \(expectedChannel.label))")
            } else {
                allConfirmed = false
            }
        }

        if let expectedVocal {
            let fresh = vocalConfirmedDuringWrite || session.readbackRevisions.vocalBoost != vocalRevAfterWrite
            if fresh && session.controlState.vocalBoost == expectedVocal {
                // confirmed
            } else if fresh, let actual = session.controlState.vocalBoost {
                mismatches.append("Vocal Boost read back \(actual.label) (expected \(expectedVocal.label))")
            } else {
                allConfirmed = false
            }
        }

        if expectedWind != nil || expectedDirectional != nil {
            let fresh = dspConfirmedDuringWrite || session.readbackRevisions.audioDsp != dspRevAfterWrite
            if !fresh {
                allConfirmed = false
            } else {
                if let expectedWind, session.controlState.windNoiseReduction != expectedWind {
                    let actualLabel = session.controlState.windNoiseReduction?.label ?? "unknown"
                    mismatches.append("Wind NR read back \(actualLabel) (expected \(expectedWind.label))")
                }
                if let expectedDirectional, session.controlState.directionalAudio != expectedDirectional {
                    let actualLabel = session.controlState.directionalAudio?.label ?? "none"
                    mismatches.append("Directional Mic read back \(actualLabel) (expected \(expectedDirectional.label))")
                }
            }
        }

        if !mismatches.isEmpty {
            return .failed(reason: "Readback mismatch: \(mismatches.joined(separator: "; ")).")
        }
        return allConfirmed
            ? .confirmed(appliedControls: appliedControls, notes: notes)
            : .acceptedAwaitingReadback(appliedControls: appliedControls, notes: notes)
    }

    /// One-tap Auditorium Stealth Mode across all DJI station cameras in the kit.
    ///
    /// Targets only connected, idle, confirmed-stopped cameras that declare hardware-verified
    /// DUML stealth capabilities. Cameras that are recording, in unknown recording state,
    /// disconnected, busy, or lack verified DUML wire bytes are never sent speculative packets
    /// and are reported honestly in `AuditoriumStealthSummary`.
    @discardableResult
    public func applyAuditoriumStealthMode() async -> AuditoriumStealthSummary {
        let djiSessions = orderedSessions
        guard !isApplyingStealthMode else {
            let busyResults = djiSessions.map {
                DJIStealthCameraResult(
                    cameraID: $0.cameraID,
                    nickname: $0.camera.nickname,
                    modelName: $0.camera.modelName,
                    status: .skippedBusy
                )
            }
            return AuditoriumStealthSummary(results: busyResults)
        }

        isApplyingStealthMode = true
        defer { isApplyingStealthMode = false }

        var preclassified: [UUID: DJIStealthCameraResult] = [:]
        var eligible: [DJIStationSession] = []

        for session in djiSessions {
            if !session.linkStatus.isConnected {
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedDisconnected
                )
                continue
            }
            if session.isCommandInFlight
                || session.isControlCommandInFlight
                || session.isTestingCapabilities
                || isRestoringCamera(session.cameraID)
            {
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedBusy
                )
                continue
            }
            switch session.telemetry.recording {
            case .recording:
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecording
                )
                continue
            case .unknown:
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecordingStateUnknown
                )
                continue
            case .stopped:
                break
            }
            let cap = session.stealthCapability
            guard cap.isSupportedBody, cap.supportsAuditoriumStealth else {
                preclassified[session.cameraID] = DJIStealthCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .unsupported(cap.statusExplanation)
                )
                continue
            }
            eligible.append(session)
        }

        let tasks = eligible.map { session in
            Task { @MainActor in
                await session.applyAuditoriumStealthMode()
            }
        }
        var executed: [UUID: DJIStealthCameraResult] = [:]
        for task in tasks {
            let result = await task.value
            executed[result.cameraID] = result
        }

        let orderedResults: [DJIStealthCameraResult] = djiSessions.compactMap { session in
            executed[session.cameraID] ?? preclassified[session.cameraID]
        }
        let summary = AuditoriumStealthSummary(results: orderedResults)
        lastStealthSummary = summary
        let stealthEntryID = UUID()
        if !summary.isFullSuccess {
            notifications.markEntryHandledByDedicatedBanner(stealthEntryID)
            notifications.dismissInfoToast()
        }
        activityLog.append(
            "stealth",
            summary.summaryText,
            severity: summary.isFullSuccess ? .info : .warning,
            id: stealthEntryID
        )
        if summary.isFullSuccess {
            notifications.post(
                category: "stealth",
                message: summary.summaryText,
                severity: .info,
                logToStore: false
            )
        }
        return summary
    }

    /// Ordered DJI Osmo Action 6 (`0x0018`) sessions eligible for the Voice Control kill-switch.
    public var action6Sessions: [DJIStationSession] {
        orderedSessions.filter(\.voiceControlCapability.isSupported)
    }

    public func dismissVoiceControlSummary() {
        lastVoiceControlSummary = nil
    }

    /// Queries Voice Control status (`0x02/0x8E` PID `0x000A`) on connected, idle, confirmed-stopped
    /// Action 6 (`0x0018`) cameras only. Never transmits to non-Action-6, recording, or unknown bodies.
    /// Uses structured concurrency so parent cancellation propagates immediately.
    public func queryAction6VoiceControl() async {
        let eligible = action6Sessions.filter { session in
            session.linkStatus.isConnected
                && session.telemetry.recording.isConfirmedStopped
                && !session.isCommandInFlight
                && !session.isControlCommandInFlight
                && !session.isTestingCapabilities
                && !isRestoringCamera(session.cameraID)
        }
        guard !eligible.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for session in eligible {
                group.addTask {
                    _ = await session.queryVoiceControlState()
                }
            }
        }
    }

    /// One-tap pre-show Action 6 (`0x0018`) Voice Control kill-switch (`0x02/0x8E` PID `0x000A = 00`)
    /// with strict `0x00` ACK + GET readback verification.
    ///
    /// Separate from Auditorium Stealth (LEDs/beeps). Only targets Action 6 (`0x0018`) cameras and
    /// strictly skips recording, unknown-state, offline, or busy bodies without sending packets.
    @discardableResult
    public func disableAction6VoiceControl() async -> DJIVoiceControlBatchSummary {
        let targets = action6Sessions
        guard !isApplyingVoiceControlKillSwitch else {
            let busyResults = targets.map {
                DJIVoiceControlCameraResult(
                    cameraID: $0.cameraID,
                    nickname: $0.camera.nickname,
                    modelName: $0.camera.modelName,
                    status: .skippedBusy
                )
            }
            return DJIVoiceControlBatchSummary(results: busyResults)
        }

        isApplyingVoiceControlKillSwitch = true
        defer { isApplyingVoiceControlKillSwitch = false }

        var preclassified: [UUID: DJIVoiceControlCameraResult] = [:]
        var eligible: [DJIStationSession] = []

        for session in targets {
            if !session.linkStatus.isConnected {
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedDisconnected
                )
                continue
            }
            if session.isCommandInFlight
                || session.isControlCommandInFlight
                || session.isTestingCapabilities
                || isRestoringCamera(session.cameraID)
            {
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedBusy
                )
                continue
            }
            switch session.telemetry.recording {
            case .recording:
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecording
                )
                continue
            case .unknown:
                preclassified[session.cameraID] = DJIVoiceControlCameraResult(
                    cameraID: session.cameraID,
                    nickname: session.camera.nickname,
                    modelName: session.camera.modelName,
                    status: .skippedRecordingStateUnknown
                )
                continue
            case .stopped:
                break
            }
            eligible.append(session)
        }

        var executed: [UUID: DJIVoiceControlCameraResult] = [:]
        await withTaskGroup(of: DJIVoiceControlCameraResult.self) { group in
            for session in eligible {
                let cameraID = session.cameraID
                let nickname = session.camera.nickname
                let modelName = session.camera.modelName
                group.addTask {
                    let outcome = await session.disableVoiceControl()
                    let status: DJIVoiceControlCameraResult.Status
                    switch outcome {
                    case .confirmedOff:
                        status = .confirmedOff
                    case .readbackMismatch(let reported):
                        status = .readbackMismatch(reported: reported)
                    case .unsupported(let reason):
                        status = .unsupported(reason)
                    case .skippedRecording:
                        status = .skippedRecording
                    case .skippedRecordingStateUnknown:
                        status = .skippedRecordingStateUnknown
                    case .skippedDisconnected:
                        status = .skippedDisconnected
                    case .skippedBusy:
                        status = .skippedBusy
                    default:
                        status = .failed(outcome.userMessage ?? "Voice Control disable failed.")
                    }
                    return DJIVoiceControlCameraResult(
                        cameraID: cameraID,
                        nickname: nickname,
                        modelName: modelName,
                        status: status
                    )
                }
            }
            for await result in group {
                executed[result.cameraID] = result
            }
        }

        let orderedResults: [DJIVoiceControlCameraResult] = targets.compactMap { session in
            executed[session.cameraID] ?? preclassified[session.cameraID]
        }
        let summary = DJIVoiceControlBatchSummary(results: orderedResults)
        lastVoiceControlSummary = summary
        activityLog.append("voiceControlSafety", summary.summaryText)
        return summary
    }
}
