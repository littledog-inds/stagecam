import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

// MARK: - Presets, Frame Rate Alignment, Optical Lens & Live Zoom

extension DJIStationSession {
    /// Validates `targetFormat` against camera-advertised `camcap_video_format` pairs.
    /// - When `requireAdvertisedTable` is `true` (preset `0x02/0x18` writes), requires a non-empty
    ///   advertised `camcap_video_format` table containing `targetFormat` so bodies without a static
    ///   fallback table (such as Pocket 4 Pro) never receive unverified format bursts.
    /// - When `requireAdvertisedTable` is `false` (FPS alignment), falls back to OpenCine's
    ///   `videoFormatFallbacks` when `camcap_video_format` has not yet arrived.
    private func videoFormatRejectionReason(
        for targetFormat: VideoFormat,
        mode: ShootingMode,
        actionDescription: String,
        requireAdvertisedTable: Bool
    ) -> String? {
        let profile = resolvedModel.captureProfile ?? DJICaptureCapabilityProfile.make(for: resolvedModel)
        let advertisedFormats = rawCameraStatus.availableVideoFormats
        if !advertisedFormats.isEmpty {
            guard advertisedFormats.contains(targetFormat) else {
                return "\(camera.nickname) does not support \(targetFormat.resolution.label) \(targetFormat.frameRate.fps)p in its current mode."
            }
            return nil
        }
        if requireAdvertisedTable {
            return "\(camera.nickname) has not advertised supported video formats (camcap_video_format) yet; wait before \(actionDescription)."
        }
        if let fallbackFormats = profile.videoFormatFallbacks[mode] {
            guard fallbackFormats.contains(targetFormat) else {
                return "\(camera.nickname) does not support \(targetFormat.resolution.label) \(targetFormat.frameRate.fps)p in its current mode."
            }
            return nil
        }
        if mode == .slowMo || mode == .timeLapse {
            return "Switch \(camera.nickname) to Video mode before \(actionDescription)."
        }
        return nil
    }

    /// Pushes a saved resolution/FPS/color preset to an idle connected camera after validating the
    /// format against advertised `camcap_video_format` and waits for camera ACK replies (`0x00`) on
    /// both `0x02/0x18` and `0x02/0x42`. Keeps requested values separate from camera-reported
    /// `telemetry` and `lastAppliedPresetName` until fresh `cam_video_param_v2` + `cam_image_effect`
    /// readback confirms.
    @discardableResult
    public func applyPreset(_ preset: CameraPreset) async -> Bool {
        await applyPresetOutcome(preset).wasAccepted
    }

    /// Applies a saved preset and distinguishes fresh readback confirmation (`.confirmed`) from
    /// `0x00` ACK acceptance awaiting telemetry (`.acceptedAwaitingReadback`).
    @discardableResult
    public func applyPresetOutcome(_ preset: CameraPreset) async -> DJISettingWriteOutcome {
        let startGen = currentGeneration
        guard hasHealthyDatalinkForControls else {
            let reason = "\(camera.nickname) is not connected."
            setLastError(reason)
            return .rejected(reason)
        }
        guard !isCommandInFlight, !isControlCommandInFlight, !isTestingCapabilities,
              !isMediaBrowseHoldingCamera, !isInPlaybackMode, !isPlaybackExitUncertain,
              !isFormatPokeInFlight, !hasUnresolvedFormatPoke
        else {
            let reason: String
            if hasUnresolvedFormatPoke || isFormatPokeInFlight {
                reason = "\(camera.nickname) preview format recovery is unresolved; wait for format confirmation."
            } else if isMediaBrowseHoldingCamera || isInPlaybackMode || isPlaybackExitUncertain {
                reason = "\(camera.nickname) cannot change preset while in playback mode."
            } else {
                reason = "\(camera.nickname) is busy with another command."
            }
            setLastError(reason)
            return .rejected(reason)
        }
        guard telemetry.recording.isConfirmedStopped else {
            let reason = "Stop \(camera.nickname) before changing resolution, frame rate, or color profile."
            setLastError(reason)
            return .rejected(reason)
        }

        let resolution: VideoResolution = switch preset.resolution {
        case .p1080: .p1080
        case .p4K: .p4K
        }
        guard let fps = VideoFrameRate.fromFps(preset.frameRate.rawValue) else {
            let reason = "Unsupported target frame rate \(preset.frameRate.label)."
            setLastError(reason)
            appendControlLog(command: "applyPreset", stage: "unsupported-format", startedAt: controlNow(), detail: preset.summary)
            return .rejected(reason)
        }
        let color: ColorMode = switch preset.colorMode {
        case .normal: .normal
        case .normal10: .normal10
        case .dLogM: .dLogM
        case .hdr: .hdr
        }

        let profile = resolvedModel.captureProfile ?? DJICaptureCapabilityProfile.make(for: resolvedModel)
        let supportedColors = CamCapColorMode.wheel(
            available: rawCameraStatus.availableColorModes,
            order: profile.labels.colorModes ?? []
        )
        if !supportedColors.isEmpty && !supportedColors.contains(color) {
            let reason = "\(camera.nickname) (\(resolvedModel.name)) does not support \(preset.colorMode.label)."
            setLastError(reason)
            appendControlLog(command: "applyPreset", stage: "unsupported-color", startedAt: controlNow(), detail: preset.summary)
            return .rejected(reason)
        }

        let mode = ShootingMode.fromStatus(rawCameraStatus.shootingMode) ?? .video
        let targetFormat = VideoFormat(resolution: resolution, frameRate: fps)
        if let formatRejection = videoFormatRejectionReason(
            for: targetFormat,
            mode: mode,
            actionDescription: "applying \(preset.name)",
            requireAdvertisedTable: true
        ) {
            setLastError(formatRejection)
            appendControlLog(command: "applyPreset", stage: "unsupported-format", startedAt: controlNow(), detail: preset.summary)
            return .rejected(formatRejection)
        }

        // Reserve pre-roll write ownership across both format and color writes so Start All,
        // concurrent presets, and preview recovery cannot interleave, WITHOUT blocking Stop Recording.
        beginPreRollWrite()
        defer { endPreRollWrite() }

        let startedAt = controlNow()
        let formatRevBefore = readbackRevisions.videoFormat

        let formatFrame = Commands.setVideoFormat(
            resolution: resolution,
            frameRate: fps,
            shootingMode: mode
        )
        let formatOutcome = await sendControlFrameAndAwaitReply(
            formatFrame,
            expectedGeneration: startGen
        )
        guard case .accepted = formatOutcome else {
            let reason = formatOutcome.description
            appendControlLog(command: "applyPreset(format)", stage: reason, startedAt: startedAt, detail: preset.name)
            let msg = "\(camera.nickname) rejected format change (\(reason))."
            setLastError(msg)
            return .rejected(msg)
        }

        // Re-check recording/playback/generation guards before sending the second frame.
        guard currentGeneration == startGen,
              !isTestingCapabilities,
              !isMediaBrowseHoldingCamera,
              !isInPlaybackMode,
              !isPlaybackExitUncertain,
              telemetry.recording.isConfirmedStopped,
              hasOpenDatalinkForControls
        else {
            let msg = "\(camera.nickname) state changed after format change; color profile skipped."
            setLastError(msg)
            return .rejected(msg)
        }

        // Capture color readback baseline IMMEDIATELY before transmitting 0x02/0x42 so an earlier
        // color push during the format wait cannot falsely confirm the color write.
        let colorRevBefore = readbackRevisions.colorMode
        let colorFrame = Commands.setColorMode(color, model: resolvedModel)
        let colorOutcome = await sendControlFrameAndAwaitReply(
            colorFrame,
            expectedGeneration: startGen
        )
        guard case .accepted = colorOutcome else {
            let reason = colorOutcome.description
            appendControlLog(command: "applyPreset(color)", stage: reason, startedAt: startedAt, detail: preset.name)
            let msg = "\(camera.nickname) applied format, but color profile failed (\(reason))."
            setLastError(msg)
            return .rejected(msg)
        }

        let sawFreshFormat = readbackRevisions.videoFormat != formatRevBefore
            && rawCameraStatus.videoFormat == targetFormat
        let sawFreshColor = readbackRevisions.colorMode != colorRevBefore
            && rawCameraStatus.colorMode == color
        setLastError(nil)
        if sawFreshFormat && sawFreshColor {
            setPendingPresetConfirmation(nil)
            setLastAppliedPresetName(preset.name)
            updateRequestedControlState {
                $0.presetName = nil
                $0.videoFormat = nil
                $0.colorMode = nil
            }
            appendControlLog(command: "applyPreset", stage: "confirmed", startedAt: startedAt, detail: preset.summary)
            return .confirmed
        } else {
            // Do NOT overwrite camera-reported telemetry or claim preset confirmation on 0x00 ACK alone.
            setPendingPresetConfirmation(
                PendingPresetConfirmation(
                    name: preset.name,
                    format: targetFormat,
                    color: color,
                    sawFormatReadback: sawFreshFormat,
                    sawColorReadback: sawFreshColor
                )
            )
            updateRequestedControlState {
                $0.presetName = preset.name
                $0.videoFormat = sawFreshFormat ? nil : targetFormat
                $0.colorMode = sawFreshColor ? nil : color
            }
            appendControlLog(command: "applyPreset", stage: "acceptedAwaitingReadback", startedAt: startedAt, detail: preset.summary)
            return .acceptedAwaitingReadback
        }
    }

    /// Changes ONLY the recording frame rate (`0x02/0x18`) while preserving the camera's current
    /// reported resolution and leaving color profile (`0x02/0x42`) untouched. Strictly blocked
    /// unless confirmed stopped and current resolution is known.
    @discardableResult
    public func setFrameRate(_ targetFPS: PresetFrameRate) async -> Bool {
        await setFrameRateOutcome(targetFPS).wasAccepted
    }

    /// Changes recording frame rate and distinguishes fresh readback confirmation (`.confirmed`),
    /// ACK awaiting readback (`.acceptedAwaitingReadback`), and rejection/contradiction (`.rejected`).
    @discardableResult
    public func setFrameRateOutcome(_ targetFPS: PresetFrameRate) async -> DJISettingWriteOutcome {
        let startGen = currentGeneration
        guard hasHealthyDatalinkForControls else {
            let reason = "\(camera.nickname) is not connected."
            setLastError(reason)
            return .rejected(reason)
        }
        guard !isCommandInFlight, !isControlCommandInFlight, !isTestingCapabilities,
              !isMediaBrowseHoldingCamera, !isInPlaybackMode, !isPlaybackExitUncertain,
              !isFormatPokeInFlight, !hasUnresolvedFormatPoke
        else {
            let reason: String
            if hasUnresolvedFormatPoke || isFormatPokeInFlight {
                reason = "\(camera.nickname) preview format recovery is unresolved; wait for format confirmation."
            } else if isMediaBrowseHoldingCamera || isInPlaybackMode || isPlaybackExitUncertain {
                reason = "\(camera.nickname) cannot change preset while in playback mode."
            } else {
                reason = "\(camera.nickname) is busy with another command."
            }
            setLastError(reason)
            return .rejected(reason)
        }
        guard telemetry.recording.isConfirmedStopped else {
            let reason = "Stop \(camera.nickname) before changing frame rate."
            setLastError(reason)
            return .rejected(reason)
        }
        guard let currentResolution = rawCameraStatus.videoFormat?.resolution
                ?? rawCameraStatus.videoResolution
        else {
            let reason = "\(camera.nickname) current resolution is unknown; cannot change FPS safely."
            setLastError(reason)
            return .rejected(reason)
        }
        guard let wireFPS = VideoFrameRate.fromFps(targetFPS.rawValue) else {
            let reason = "Unsupported target frame rate \(targetFPS.label)."
            setLastError(reason)
            return .rejected(reason)
        }
        let mode = ShootingMode.fromStatus(rawCameraStatus.shootingMode) ?? .video
        let targetFormat = VideoFormat(resolution: currentResolution, frameRate: wireFPS)
        if let rejection = videoFormatRejectionReason(
            for: targetFormat,
            mode: mode,
            actionDescription: "aligning to \(targetFPS.label)",
            requireAdvertisedTable: false
        ) {
            setLastError(rejection)
            return .rejected(rejection)
        }

        beginPreRollWrite()
        defer { endPreRollWrite() }

        let startedAt = controlNow()
        let formatRevBefore = readbackRevisions.videoFormat
        let formatFrame = Commands.setVideoFormat(
            resolution: currentResolution,
            frameRate: wireFPS,
            shootingMode: mode
        )
        let outcome = await sendControlFrameAndAwaitReply(formatFrame, expectedGeneration: startGen)
        guard case .accepted = outcome else {
            let reason = outcome.description
            appendControlLog(command: "setFrameRate", stage: reason, startedAt: startedAt, detail: targetFPS.label)
            let msg = "\(camera.nickname) rejected \(targetFPS.label) change (\(reason))."
            setLastError(msg)
            return .rejected(msg)
        }

        let sawFreshFormatReadback = readbackRevisions.videoFormat != formatRevBefore
        if sawFreshFormatReadback {
            if rawCameraStatus.videoFormat == targetFormat {
                setLastError(nil)
                updateRequestedControlState {
                    $0.frameRate = nil
                    $0.videoFormat = nil
                }
                appendControlLog(
                    command: "setFrameRate",
                    stage: "confirmed",
                    startedAt: startedAt,
                    detail: "\(currentResolution.label) \(targetFPS.label)"
                )
                return .confirmed
            } else {
                // Fresh contradictory readback arrived (e.g. camera stayed on 25p): preserve camera
                // truth in telemetry/rawStatus and surface the mismatch honestly.
                updateRequestedControlState {
                    $0.frameRate = nil
                    $0.videoFormat = nil
                }
                let reportedDesc = rawCameraStatus.videoFormat?.chipLabel
                    ?? telemetry.frameRate.map { "\(Int($0.rounded()))p" }
                    ?? "unknown format"
                let msg = "\(camera.nickname) reported \(reportedDesc) instead of requested \(targetFPS.label)."
                setLastError(msg)
                appendControlLog(command: "setFrameRate", stage: "readbackMismatch", startedAt: startedAt, detail: msg)
                return .rejected(msg)
            }
        }

        setLastError(nil)
        updateRequestedControlState {
            $0.frameRate = targetFPS
            $0.videoFormat = targetFormat
        }
        // No fresh `cam_video_param_v2` arrived yet: clear stale pre-alignment FPS (in both
        // rawStatus and telemetry) so Start All never logs the stale pre-alignment rate and
        // unrelated battery frames cannot resurrect it before fresh readback arrives.
        clearStaleFrameRateIfMismatch(targetFPS: targetFPS, currentResolution: currentResolution)
        appendControlLog(
            command: "setFrameRate",
            stage: "acceptedAwaitingReadback",
            startedAt: startedAt,
            detail: "\(currentResolution.label) \(targetFPS.label)"
        )
        return .acceptedAwaitingReadback
    }

    /// Switches to a specific physical optical lens stop (`0x02/0xB8`), validating capability
    /// availability for the active shooting mode and resolution and awaiting camera ACK (`0x00`).
    /// Never disrupts or blocks active recording; rejects unsupported stops without wire traffic.
    @discardableResult
    public func selectOpticalLens(_ lens: OpticalLens) async -> Bool {
        let startGen = currentGeneration
        let startedAt = controlNow()
        let profile = opticalLensProfile

        guard profile.isMultiLens else {
            let reason = "\(camera.nickname) has a single fixed optical lens."
            setLastError(reason)
            appendControlLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: reason)
            return false
        }
        guard let canonicalLens = profile.matchingLens(for: lens) else {
            let reason = "\(camera.nickname) does not have a \(lens.displayLabel) optical lens."
            setLastError(reason)
            appendControlLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: lens.displayLabel)
            return false
        }
        if case .unavailable(let reason) = profile.availability(of: canonicalLens, in: opticalCaptureContext) {
            setLastError("\(camera.nickname): \(reason)")
            appendControlLog(
                command: "selectOpticalLens",
                stage: "rejected",
                startedAt: startedAt,
                detail: "\(canonicalLens.displayLabel) (\(reason))"
            )
            return false
        }
        if let blockReason = profile.zoomWriteBlockReason(in: opticalCaptureContext) {
            setLastError("\(camera.nickname): \(blockReason)")
            appendControlLog(
                command: "selectOpticalLens",
                stage: "rejected",
                startedAt: startedAt,
                detail: "\(canonicalLens.displayLabel) (\(blockReason))"
            )
            return false
        }
        guard !isZoomCommandInFlight, pendingShotPresetID == nil else {
            setLastError("\(camera.nickname) is already switching zoom, lens, or recalling a shot.")
            appendControlLog(command: "selectOpticalLens", stage: "notSent", startedAt: startedAt, detail: "zoom/recall command in flight")
            return false
        }
        guard hasHealthyDatalinkForControls else {
            setLastError("\(camera.nickname) is not connected.")
            appendControlLog(command: "selectOpticalLens", stage: "notSent", startedAt: startedAt, detail: "not connected")
            return false
        }
        guard !isInPlaybackMode, !isPlaybackExitUncertain, !isMediaBrowseHoldingCamera else {
            setLastError("\(camera.nickname) cannot switch lenses while in playback mode.")
            appendControlLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: "in playback")
            return false
        }
        guard canonicalLens.zoomFactor.isFinite, canonicalLens.zoomFactor >= CamFov.minFactor else {
            let reason = "\(camera.nickname) cannot address \(canonicalLens.displayLabel) over DJI zoom control."
            setLastError(reason)
            appendControlLog(command: "selectOpticalLens", stage: "rejected", startedAt: startedAt, detail: canonicalLens.displayLabel)
            return false
        }

        let myZoomToken = beginZoomCommand(
            pendingOpticalLensID: canonicalLens.id,
            pendingZoomStopID: canonicalLens.id
        )
        defer {
            endZoomCommand(token: myZoomToken)
        }

        let priorZoomRevision = currentZoomTelemetryRevision
        let frame = Commands.setZoom(factor: canonicalLens.zoomFactor)
        let outcome = await sendControlFrameAndAwaitReply(
            frame,
            expectedGeneration: startGen,
            timeout: settingReplyTimeout
        )
        // Ignore retired connections so a drop/reconnect error set by `scheduleReconnect` is never overwritten.
        guard currentGeneration == startGen, isZoomCommandTokenCurrent(myZoomToken) else {
            return false
        }
        guard case .accepted = outcome else {
            let reason = outcome.description
            appendControlLog(command: "selectOpticalLens", stage: reason, startedAt: startedAt, detail: canonicalLens.displayLabel)
            setLastError("\(camera.nickname) lens switch to \(canonicalLens.displayLabel) failed (\(reason)).")
            return false
        }

        if currentZoomTelemetryRevision != priorZoomRevision, let reported = rawCameraStatus.zoomFactor {
            applyConfirmedZoomFactorReadback(reported, updateReportedZoomFactor: false)
            updateRequestedControlState {
                $0.opticalLensID = nil
                $0.zoomFactor = nil
            }
            let matchedTarget = doesReportedZoom(
                reported,
                matchTargetFactor: canonicalLens.zoomFactor,
                targetLens: canonicalLens
            )
            if matchedTarget {
                confirmCapability(.switchLensOrZoom)
                appendControlLog(command: "selectOpticalLens", stage: "confirmed", startedAt: startedAt, detail: canonicalLens.displayLabel)
            } else {
                appendControlLog(
                    command: "selectOpticalLens",
                    stage: "readbackMismatch",
                    startedAt: startedAt,
                    detail: String(format: "%@ (reported %.1fx)", canonicalLens.displayLabel, reported)
                )
            }
        } else {
            // Keep requested lens separate from camera-reported zoom/lens telemetry until fresh
            // `cam_lens_state` / `cam_fov` readback arrives.
            armPendingZoomCapabilityConfirmation()
            updateRequestedControlState {
                $0.opticalLensID = canonicalLens.id
                $0.zoomFactor = canonicalLens.zoomFactor
            }
            appendControlLog(command: "selectOpticalLens", stage: "acceptedAwaitingReadback", startedAt: startedAt, detail: canonicalLens.displayLabel)
        }
        setPendingActiveShotPreset(nil)
        setActiveShotPresetID(nil)
        setLastError(nil)
        return true
    }

    /// Selects any optical or digital zoom stop derived from `featureProfile`, validating
    /// availability (mode, resolution, color, firmware, and playback/recording safety) without
    /// disrupting active recording.
    @discardableResult
    public func selectZoomStop(_ stop: CameraZoomStopOption) async -> Bool {
        let zoomCaps = featureProfile.lensAndZoom
        guard zoomCaps.zoomWriteSupport.isInteractive else {
            let reason = zoomCaps.zoomWriteSupport.detailText
                ?? "\(camera.nickname) does not support remote zoom writes."
            setLastError("\(camera.nickname): \(reason)")
            return false
        }
        if let blockReason = zoomCaps.writeBlockReason {
            setLastError("\(camera.nickname): \(blockReason)")
            return false
        }
        guard let matchedStop = zoomCaps.stops.first(where: { $0.id == stop.id })
            ?? zoomCaps.matchingStop(forZoomFactor: stop.zoomFactor)
        else {
            setLastError("\(camera.nickname) does not offer \(stop.displayLabel).")
            return false
        }
        guard matchedStop.isAvailable else {
            let reason = matchedStop.unavailableReason ?? "\(matchedStop.displayLabel) is currently unavailable."
            setLastError("\(camera.nickname): \(reason)")
            return false
        }
        if matchedStop.isOpticalNative, opticalLensProfile.isMultiLens, let opticalLens = matchedStop.opticalLens {
            return await selectOpticalLens(opticalLens)
        }
        return await setZoom(factor: matchedStop.zoomFactor)
    }

    /// Sends a live zoom factor (`0x02/0xB8`) on zoom-capable bodies and confirms the camera reply
    /// before marking zoom supported or updating the displayed stop. Safe while recording or stopped.
    @discardableResult
    public func setZoom(factor: Double) async -> Bool {
        let startGen = currentGeneration
        if let blockReason = opticalLensProfile.zoomWriteBlockReason(in: opticalCaptureContext) {
            setLastError("\(camera.nickname): \(blockReason)")
            return false
        }
        let allowedStops = supportedZoomStops
        guard let maxAllowed = allowedStops.max(), maxAllowed > 1.0 else {
            setLastError("\(camera.nickname) does not allow remote zoom in its current mode.")
            return false
        }
        guard !isZoomCommandInFlight, pendingShotPresetID == nil else {
            setLastError("\(camera.nickname) is already switching zoom, lens, or recalling a shot.")
            return false
        }
        guard hasHealthyDatalinkForControls else {
            setLastError("\(camera.nickname) is not connected.")
            return false
        }
        guard !isInPlaybackMode, !isPlaybackExitUncertain, !isMediaBrowseHoldingCamera else {
            setLastError("\(camera.nickname) cannot zoom while in playback mode.")
            return false
        }
        guard factor.isFinite else { return false }
        let clamped = min(maxAllowed, max(1.0, factor))
        let baselineZoom = reportedZoomFactor
        let feedbackSeqBeforeSend = currentZoomFeedbackSequence
        let startedAt = controlNow()

        let pendingStop = featureProfile.lensAndZoom.matchingStop(forZoomFactor: clamped)
        let myZoomToken = beginZoomCommand(
            pendingOpticalLensID: nil,
            pendingZoomStopID: pendingStop?.id ?? CameraZoomStopOption.digitalID(forZoomFactor: clamped)
        )
        defer {
            endZoomCommand(token: myZoomToken)
        }

        let priorZoomRevision = currentZoomTelemetryRevision
        let frame = Commands.setZoom(factor: clamped)
        let outcome = await sendControlFrameAndAwaitReply(
            frame,
            expectedGeneration: startGen,
            timeout: settingReplyTimeout
        )
        // Ignore retired connections so a drop/reconnect error set by `scheduleReconnect` is never overwritten.
        guard currentGeneration == startGen, isZoomCommandTokenCurrent(myZoomToken) else {
            return false
        }
        guard case .accepted = outcome else {
            let reason = outcome.description
            appendControlLog(command: "setZoom", stage: reason, startedAt: startedAt, detail: String(format: "%.1fx", clamped))
            setLastError("\(camera.nickname) zoom failed (\(reason)).")
            return false
        }
        // Keep `currentZoomFactor`, `reportedZoomFactor`, and `hasReportedZoomFactor` strictly
        // tied to live camera feedback (`cam_fov`/`cam_lens_state`) so a `0x00` ACK alone never
        // overwrites observed lens/zoom telemetry before fresh readback arrives.
        let currentMaxAllowed = supportedZoomStops.max()
        let zoomLogStage: String
        let zoomLogDetail: String
        let requestedLens = opticalLensProfile.isMultiLens
            ? opticalLensProfile.activeLens(forZoomFactor: clamped)
            : nil
        if currentZoomTelemetryRevision != priorZoomRevision,
           let reported = rawCameraStatus.zoomFactor,
           let currentMaxAllowed,
           reported <= currentMaxAllowed + 0.05
        {
            applyConfirmedZoomFactorReadback(reported, updateReportedZoomFactor: true)
            updateRequestedControlState {
                $0.zoomFactor = nil
                $0.opticalLensID = nil
            }
            let matchedTarget = doesReportedZoom(
                reported,
                matchTargetFactor: clamped,
                targetLens: requestedLens
            )
            if matchedTarget {
                confirmCapability(.switchLensOrZoom)
                zoomLogStage = "confirmed"
                zoomLogDetail = String(format: "%.1fx", reported)
            } else {
                zoomLogStage = "readbackMismatch"
                zoomLogDetail = String(format: "requested %.1fx, reported %.1fx", clamped, reported)
            }
        } else {
            armPendingZoomCapabilityConfirmation()
            updateRequestedControlState {
                $0.zoomFactor = clamped
                $0.opticalLensID = requestedLens?.id
            }
            zoomLogStage = "acceptedAwaitingReadback"
            zoomLogDetail = String(format: "%.1fx", clamped)
        }
        setPendingActiveShotPreset(nil)
        setActiveShotPresetID(nil)
        if let baselineZoom, currentGeneration == startGen {
            let sawFreshFeedback = currentZoomFeedbackSequence > feedbackSeqBeforeSend
            if sawFreshFeedback, let live = reportedZoomFactor, abs(live - baselineZoom) >= 0.25 {
                setLastAcceptedZoomRequest(nil)
            } else {
                setLastAcceptedZoomRequest(
                    AcceptedZoomRequest(
                        baselineFactor: baselineZoom,
                        requestedFactor: clamped,
                        observedFeedbackAfterAck: sawFreshFeedback
                    )
                )
            }
        }
        setLastError(nil)
        appendControlLog(
            command: "setZoom",
            stage: zoomLogStage,
            startedAt: startedAt,
            detail: zoomLogDetail
        )
        return true
    }
}
