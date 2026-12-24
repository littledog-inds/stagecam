import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

// MARK: - Gimbal Framing & Shot Recall

extension DJIStationSession {
    /// Model-aware usable mechanical gimbal pan range (`-62°…+218°` on Pocket 4 Pro;
    /// `-48°…+225°` on Pocket 3 / default).
    public var gimbalPanRange: ClosedRange<Double> {
        DJIGimbalPanPolicy.usablePanRange(for: resolvedModel)
    }

    /// Hardware-derived Shot Recall capability profile for this DJI camera body.
    public var shotRecallCapability: ShotRecallCapability {
        ShotRecallCapability.make(
            forDJIModel: resolvedModel,
            opticalLensProfile: opticalLensProfile,
            supportedZoomStops: nil
        )
    }

    /// True when fresh `0x04/0x05` gimbal attitude telemetry has been received within the model's
    /// feedback window (`300 ms` on DJI Pocket bodies).
    public var hasLiveGimbalAttitude: Bool {
        guard linkStatus.isConnected,
              lastGimbalYawDeg != nil,
              lastGimbalDisplayPitchDeg != nil,
              lastGimbalNativePitchDeg != nil,
              lastGimbalNativePitchWire != nil,
              let attitudeAt = lastGimbalAttitudeAt
        else { return false }
        let maxFeedbackAge = resolvedModel.motion?.feedbackMaxAge ?? .milliseconds(300)
        return (controlNow() - attitudeAt) <= maxFeedbackAge
    }

    /// On-demand unwrapped live gimbal yaw in degrees read directly from `@ObservationIgnored`
    /// `0x04/0x05` telemetry (zero 50 Hz SwiftUI invalidation on A12). Returns `nil` when offline
    /// or before attitude telemetry arrives.
    public var liveGimbalYawDeg: Double? {
        guard linkStatus.isConnected, let rawYaw = lastGimbalYawDeg else { return nil }
        let unwrapped = ShotRecallGimbalFraming.unwrapLiveYaw(rawYaw, for: resolvedModel)
        return unwrapped.isFinite ? unwrapped : nil
    }

    /// On-demand live gimbal display pitch in degrees (`+` up, `-` down) read directly from
    /// `@ObservationIgnored` telemetry (zero SwiftUI invalidation).
    public var liveGimbalDisplayPitchDeg: Double? {
        guard linkStatus.isConnected, let pitch = lastGimbalDisplayPitchDeg, pitch.isFinite else { return nil }
        return pitch
    }

    /// Slews the gimbal to a bounded display `(yawDeg, pitchDeg)` target (`0x04/0x14` timed move),
    /// resolving native pitch dynamically from the live camera pose and enforcing model-aware
    /// mechanical reach and `< 180°` cross-stop pan safety. Never interrupts recording.
    @discardableResult
    public func moveGimbalToDisplayTarget(
        yawDeg: Double,
        pitchDeg: Double,
        durationSeconds: TimeInterval = 0.5
    ) async -> DJICameraControlOutcome {
        guard controlCapabilities.supportsGimbal else {
            return .blockedUnsupported("\(camera.nickname) does not have a motorized gimbal.")
        }
        guard yawDeg.isFinite, pitchDeg.isFinite, durationSeconds.isFinite else {
            return .invalidParameter("Gimbal target angle and duration must be finite.")
        }
        guard let liveNative = lastGimbalNativePitchDeg,
              let liveDisplayPitch = lastGimbalDisplayPitchDeg
        else {
            return .invalidParameter("Gimbal attitude not ready yet; wait for camera pose telemetry.")
        }
        let clampedPitch = GimbalReach.clampTilt(pitchDeg)
        var targetNativeInput = liveNative - (clampedPitch - liveDisplayPitch)
        while targetNativeInput > 180.0 { targetNativeInput -= 360.0 }
        while targetNativeInput < -180.0 { targetNativeInput += 360.0 }
        return await controls.moveGimbalTimed(
            yawDeg: yawDeg,
            nativePitchDeg: targetNativeInput,
            durationSeconds: durationSeconds
        )
    }

    /// Current live gimbal pan/tilt framing snapshot read on demand from fresh `@ObservationIgnored`
    /// `0x04/0x05` telemetry (zero 50 Hz SwiftUI invalidation on A12). Returns `nil` when attitude
    /// is missing or stale so callers never invent fabricated coordinates.
    public var currentGimbalFramingSnapshot: ShotRecallGimbalFraming? {
        guard shotRecallCapability.supportsGimbalFraming,
              hasLiveGimbalAttitude,
              let rawYaw = lastGimbalYawDeg,
              let displayPitch = lastGimbalDisplayPitchDeg
        else { return nil }
        let liveYaw = ShotRecallGimbalFraming.unwrapLiveYaw(rawYaw, for: resolvedModel)
        let panRange = DJIGimbalPanPolicy.usablePanRange(for: resolvedModel)
        guard panRange.contains(liveYaw),
              (ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg).contains(displayPitch)
        else { return nil }
        return ShotRecallGimbalFraming(
            yawDeg: liveYaw,
            pitchDeg: displayPitch,
            nativePitchDeg: lastGimbalNativePitchDeg,
            useRecenterCommand: false
        )
    }

    /// Captures the camera's live gimbal framing, optical lens, and zoom factor as a new
    /// `ShotRecallPreset` draft. Returns `nil` if fresh required telemetry is unavailable so
    /// Save Current never invents a centered 1x position that does not match the camera.
    public func captureCurrentShotPreset(
        name: String,
        transitionDurationSeconds: Double = ShotRecallPreset.defaultTransitionDurationSeconds
    ) -> ShotRecallPreset? {
        guard linkStatus.isConnected else { return nil }
        let cap = shotRecallCapability
        guard cap.isSupported else { return nil }

        let framing: ShotRecallGimbalFraming?
        if cap.supportsGimbalFraming {
            guard let liveFraming = currentGimbalFramingSnapshot else { return nil }
            framing = liveFraming
        } else {
            framing = nil
        }

        let lensID: String? = (cap.supportsOpticalLens && hasReportedZoomFactor)
            ? activeOpticalLens?.id
            : nil
        let zoom: Double? = (cap.supportsDigitalZoom && hasReportedZoomFactor)
            ? currentZoomFactor
            : nil

        let draft = ShotRecallPreset(
            name: name,
            gimbalFraming: framing,
            opticalLensID: lensID,
            zoomFactor: zoom,
            transitionDurationSeconds: transitionDurationSeconds
        )
        return draft.hasActionableTarget ? draft : nil
    }

    /// Clears `activeShotPresetID` when a manual gimbal/lens adjustment or preset deletion
    /// invalidates the active highlight.
    public func clearActiveShotPresetIfMatches(_ presetID: UUID? = nil) {
        clearShotPresetHighlight(matching: presetID)
    }

    /// Recalls a saved `ShotRecallPreset` serially through the session's live-safe control gate.
    ///
    /// Hard safety guarantees:
    /// - Strictly capability-gated per camera model (never sends gimbal frames to non-gimbal bodies).
    /// - Never collides with in-flight recording commands (`isCommandInFlight`) and never blocks or
    ///   triggers `stopRecording`.
    /// - Permits live-safe gimbal + optical lens/zoom recall while recording on DJI Pocket bodies,
    ///   while honoring `OpticalLensProfile.zoomWriteBlockReason` (e.g. D-Log2) and mode/resolution
    ///   zoom ceilings.
    /// - Verifies camera DUML ACKs (`0x00`) for recenter and optical lens/zoom stages and returns a
    ///   structured `ShotRecallResult`.
    @discardableResult
    public func recallShotPreset(_ preset: ShotRecallPreset) async -> ShotRecallResult {
        let normalized = preset.normalized()
        let startGen = currentGeneration
        let startedAt = controlNow()
        let cap = shotRecallCapability

        func finish(
            outcome: ShotRecallOutcome,
            gimbalStage: ShotRecallStageStatus,
            lensOrZoomStage: ShotRecallStageStatus,
            summary: String,
            logStage: String,
            recordErrors: Bool = true
        ) -> ShotRecallResult {
            let result = ShotRecallResult(
                presetID: normalized.id,
                presetName: normalized.name,
                outcome: outcome,
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensOrZoomStage,
                summaryMessage: summary
            )
            if currentGeneration == startGen {
                setLastShotRecallResult(result)
                let awaitingLensReadback: Bool = {
                    if case .acceptedAwaitingReadback = lensOrZoomStage { return true }
                    return false
                }()
                if outcome.isSuccess {
                    if awaitingLensReadback {
                        // Do NOT highlight `activeShotPresetID` until fresh zoom/lens telemetry confirms.
                        setActiveShotPresetID(nil)
                    } else {
                        setPendingActiveShotPreset(nil)
                        setActiveShotPresetID(normalized.id)
                    }
                    setLastError(nil)
                    clearControlError()
                } else if recordErrors {
                    setPendingActiveShotPreset(nil)
                    setActiveShotPresetID(nil)
                    if let msg = outcome.errorMessage {
                        setLastError(msg)
                        recordControlError(msg)
                    }
                }
                appendControlLog(
                    command: "recallShotPreset",
                    stage: logStage,
                    startedAt: startedAt,
                    detail: "\(normalized.name): \(summary)"
                )
            }
            return result
        }

        guard cap.isSupported else {
            return finish(
                outcome: .blockedUnsupported(cap.summaryReason),
                gimbalStage: .skipped(reason: "Unsupported"),
                lensOrZoomStage: .skipped(reason: "Unsupported"),
                summary: cap.summaryReason,
                logStage: "unsupported"
            )
        }

        let wantsGimbal = normalized.gimbalFraming != nil && cap.supportsGimbalFraming
        let unsupportedGimbalOnly = normalized.gimbalFraming != nil && !cap.supportsGimbalFraming
        let wantsLensOrZoom = (normalized.opticalLensID != nil && cap.supportsOpticalLens)
            || (normalized.zoomFactor != nil && cap.supportsDigitalZoom)

        if !wantsGimbal && !wantsLensOrZoom {
            let reason = unsupportedGimbalOnly
                ? "\(camera.nickname) does not have a motorized gimbal."
                : "\(camera.nickname) has no supported shot target in \(normalized.name)."
            return finish(
                outcome: .blockedUnsupported(reason),
                gimbalStage: .skipped(reason: reason),
                lensOrZoomStage: .skipped(reason: "None requested"),
                summary: reason,
                logStage: "unsupported"
            )
        }

        guard linkStatus.isConnected, hasHealthyDatalinkForControls else {
            let reason = "\(camera.nickname) is not connected."
            return finish(
                outcome: .blockedDisconnected(reason),
                gimbalStage: .skipped(reason: "Disconnected"),
                lensOrZoomStage: .skipped(reason: "Disconnected"),
                summary: reason,
                logStage: "notSent"
            )
        }

        guard !isInPlaybackMode, !isPlaybackExitUncertain, !isMediaBrowseHoldingCamera else {
            let reason = "\(camera.nickname) cannot recall shots while in playback mode."
            return finish(
                outcome: .blockedInPlayback(reason),
                gimbalStage: .skipped(reason: "In playback"),
                lensOrZoomStage: .skipped(reason: "In playback"),
                summary: reason,
                logStage: "rejected"
            )
        }

        guard !isCommandInFlight,
              !isTestingCapabilities,
              !isControlCommandInFlight,
              !isZoomCommandInFlight,
              pendingShotPresetID == nil
        else {
            let reason = "\(camera.nickname) is busy with another command."
            return finish(
                outcome: .blockedBusy(reason),
                gimbalStage: .skipped(reason: "Busy"),
                lensOrZoomStage: .skipped(reason: "Busy"),
                summary: reason,
                logStage: "busy"
            )
        }

        // Pre-flight stage planning before transmitting any wire frames.
        enum GimbalPlan {
            case none(reason: String)
            case recenter
            case timedMove(frame: Duml.Frame, detail: String)
        }

        let gimbalPlan: GimbalPlan
        if wantsGimbal, let framing = normalized.gimbalFraming {
            if framing.useRecenterCommand {
                gimbalPlan = .recenter
            } else {
                // OpenCine `HeadTrackStop.drivenModes` / OpenPocketCine#638: absolute `0x04/0x14`
                // targets can jump 73–124° in FPV and are unverified in Direction Lock.
                for activeGimbalMode in [controlState.gimbalMode, requestedControlState.gimbalMode].compactMap({ $0 }) {
                    if activeGimbalMode != .follow && activeGimbalMode != .tiltLocked {
                        let reason = "Timed gimbal recall is unavailable in \(activeGimbalMode.label) mode; switch to Follow or Tilt Locked."
                        return finish(
                            outcome: .failed(reason),
                            gimbalStage: .failed(reason: reason),
                            lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                            summary: reason,
                            logStage: "unsafeMode"
                        )
                    }
                }

                guard let wire = lastGimbalNativePitchWire,
                      let liveNative = lastGimbalNativePitchDeg,
                      let rawLiveYaw = lastGimbalYawDeg,
                      let liveDisplayPitch = lastGimbalDisplayPitchDeg,
                      let attitudeAt = lastGimbalAttitudeAt
                else {
                    let reason = "Gimbal attitude not ready yet; wait for camera pose telemetry."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "invalidPose"
                    )
                }
                let maxFeedbackAge = resolvedModel.motion?.feedbackMaxAge ?? .milliseconds(300)
                guard (controlNow() - attitudeAt) <= maxFeedbackAge else {
                    let reason = "Gimbal attitude is stale; wait for fresh camera pose telemetry."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "stalePose"
                    )
                }

                // Preserve unclamped measured yaw so out-of-range live poses fail closed against
                // the model's exact usable mechanical pan bounds (`-62°…+218°` on Pocket 4 Pro).
                let panRange = DJIGimbalPanPolicy.usablePanRange(for: resolvedModel)
                let liveYawUnwrapped = ShotRecallGimbalFraming.unwrapLiveYaw(rawLiveYaw, for: resolvedModel)
                guard ShotRecallGimbalFraming.canSafelyMove(
                    fromLiveYaw: liveYawUnwrapped,
                    livePitchDeg: liveDisplayPitch,
                    to: framing,
                    for: resolvedModel
                ) else {
                    let liveOutOfReach = !panRange.contains(liveYawUnwrapped)
                        || !(ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg).contains(liveDisplayPitch)
                    let targetOutOfReach = !panRange.contains(framing.yawDeg)
                        || !(ShotRecallGimbalFraming.tiltMinDeg...ShotRecallGimbalFraming.tiltMaxDeg).contains(framing.pitchDeg)
                    let reason: String
                    if liveOutOfReach {
                        reason = "Gimbal is currently outside safe pan/tilt reach; recenter before recalling \(normalized.name)."
                    } else if targetOutOfReach {
                        reason = "Shot \(normalized.name) pan/tilt target is outside \(resolvedModel.name)'s usable reach (\(Int(panRange.lowerBound))°…+\(Int(panRange.upperBound))°)."
                    } else {
                        let panDelta = Int(abs(framing.yawDeg - liveYawUnwrapped).rounded())
                        reason = "Shot \(normalized.name) requires a \(panDelta)° pan across the gimbal stop; recenter or pan closer before recalling."
                    }
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "unsafeArc"
                    )
                }

                // Always recalculate target native pitch from the live camera pose (OpenCine
                // `GimbalMoveEngine.planFromLive`) so handle tilt changes after saving never shift framing.
                var targetNativeInput = liveNative - (framing.pitchDeg - liveDisplayPitch)
                while targetNativeInput > 180 { targetNativeInput -= 360 }
                while targetNativeInput < -180 { targetNativeInput += 360 }

                guard let continuousPitch = wire.target(targetNativeInput, around: liveNative),
                      let resolvedPitch = wire.wireDeg(continuousPitch, live: liveNative)
                else {
                    let reason = "Gimbal pitch target is outside safe reach from current attitude."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "outOfReach"
                    )
                }

                let clampedYaw = DJIGimbalPanPolicy.clampPan(framing.yawDeg, for: resolvedModel)
                let duration = ShotRecallPreset.sanitizeTransitionDuration(normalized.transitionDurationSeconds)
                guard let frame = DJIGimbalPanPolicy.makeTimedTargetFrame(
                    yawDeg: clampedYaw,
                    nativePitchDeg: resolvedPitch,
                    duration: duration,
                    for: resolvedModel,
                    nativePitch: wire
                ) else {
                    let reason = "Gimbal target angle or transition duration is out of range."
                    return finish(
                        outcome: .failed(reason),
                        gimbalStage: .failed(reason: reason),
                        lensOrZoomStage: .skipped(reason: "Aborted before lens/zoom"),
                        summary: reason,
                        logStage: "invalidParameter"
                    )
                }
                let detail = String(
                    format: "Pan %.1f° · Tilt %.1f° (%.1fs)",
                    locale: Locale(identifier: "en_US_POSIX"),
                    clampedYaw,
                    framing.pitchDeg,
                    duration
                )
                gimbalPlan = .timedMove(frame: frame, detail: detail)
            }
        } else if unsupportedGimbalOnly {
            gimbalPlan = .none(reason: "Camera has no motorized gimbal")
        } else {
            gimbalPlan = .none(reason: "Not configured in preset")
        }

        enum LensZoomPlan {
            case none(reason: String)
            case blocked(reason: String)
            case setZoom(factor: Double, lens: OpticalLens?)
        }

        func evaluateLensZoomPlan() -> LensZoomPlan {
            guard wantsLensOrZoom else {
                return .none(reason: "Not configured in preset")
            }
            let profile = opticalLensProfile
            let context = opticalCaptureContext
            let featureZoom = featureProfile.lensAndZoom
            if let blockReason = profile.zoomWriteBlockReason(in: context) {
                return .blocked(reason: blockReason)
            }
            func firmwareCeilingBlockReason(for factor: Double) -> String? {
                if let matched = featureZoom.matchingStop(forZoomFactor: factor), !matched.isAvailable {
                    return matched.unavailableReason ?? "\(matched.displayLabel) is unavailable on current firmware."
                }
                if let maxLegal = featureZoom.legalZoomFactors.max(), factor > maxLegal + 1e-6 {
                    if let fwBlocked = featureZoom.stops.first(where: {
                        !$0.isAvailable && $0.firmwareRequirement != nil && factor >= $0.zoomFactor - OpticalLensProfile.zoomMatchTolerance
                    }), let reason = fwBlocked.unavailableReason {
                        return reason
                    }
                    return "\(camera.nickname) caps zoom at \(OpticalLens.formatZoomLabel(maxLegal)) on current firmware."
                }
                return nil
            }
            if let requestedLensID = normalized.opticalLensID, cap.supportsOpticalLens {
                guard let matchedLens = profile.lenses.first(where: { $0.id == requestedLensID }) else {
                    return .blocked(reason: "\(camera.nickname) does not have optical lens \(requestedLensID).")
                }
                if case .unavailable(let reason) = profile.availability(of: matchedLens, in: context) {
                    return .blocked(reason: reason)
                }
                if let requestedZoom = normalized.zoomFactor, cap.supportsDigitalZoom {
                    let targetFactor = max(matchedLens.zoomFactor, requestedZoom)
                    if let reason = profile.zoomFactorBlockReason(
                        targetFactor,
                        in: context,
                        cameraName: camera.nickname
                    ) {
                        return .blocked(reason: reason)
                    }
                    if let fwReason = firmwareCeilingBlockReason(for: targetFactor) {
                        return .blocked(reason: fwReason)
                    }
                    let effectiveLens = profile.activeLens(forZoomFactor: targetFactor) ?? matchedLens
                    return .setZoom(factor: targetFactor, lens: effectiveLens)
                }
                if let reason = profile.zoomFactorBlockReason(
                    matchedLens.zoomFactor,
                    in: context,
                    cameraName: camera.nickname
                ) {
                    return .blocked(reason: reason)
                }
                if let fwReason = firmwareCeilingBlockReason(for: matchedLens.zoomFactor) {
                    return .blocked(reason: fwReason)
                }
                return .setZoom(factor: matchedLens.zoomFactor, lens: matchedLens)
            }
            if let requestedZoom = normalized.zoomFactor, cap.supportsDigitalZoom {
                if let reason = profile.zoomFactorBlockReason(
                    requestedZoom,
                    in: context,
                    cameraName: camera.nickname
                ) {
                    return .blocked(reason: reason)
                }
                if let fwReason = firmwareCeilingBlockReason(for: requestedZoom) {
                    return .blocked(reason: fwReason)
                }
                let effectiveLens = profile.isMultiLens ? profile.activeLens(forZoomFactor: requestedZoom) : nil
                return .setZoom(factor: requestedZoom, lens: effectiveLens)
            }
            return .none(reason: "Not configured in preset")
        }

        let initialLensZoomPlan = evaluateLensZoomPlan()

        // If this is a lens/zoom-only preset and preflight blocked it, fail cleanly with zero wire traffic.
        if case .none = gimbalPlan, case .blocked(let reason) = initialLensZoomPlan {
            return finish(
                outcome: .failed(reason),
                gimbalStage: .skipped(reason: unsupportedGimbalOnly ? "Camera has no motorized gimbal" : "Not configured"),
                lensOrZoomStage: .failed(reason: reason),
                summary: reason,
                logStage: "rejected"
            )
        }

        // Reserve live-safe serial shot recall gate (never holds `isCommandInFlight` so recording
        // start/stop commands remain unblocked and top-priority).
        let myRecallToken = beginShotRecall(presetID: normalized.id)
        defer {
            endShotRecall(token: myRecallToken)
        }

        // Stage 1: Gimbal positioning (`0x04/0x4C FE 08` recenter ACK or `0x04/0x14` timed target).
        let gimbalStage: ShotRecallStageStatus
        switch gimbalPlan {
        case .none(let reason):
            gimbalStage = .skipped(reason: reason)

        case .recenter:
            let reply = await sendControlFrameAndAwaitReply(
                Commands.gimbalRecenter(),
                expectedGeneration: startGen,
                timeout: controlReplyTimeout
            )
            guard currentGeneration == startGen, isShotRecallTokenCurrent(myRecallToken) else {
                return finish(
                    outcome: .failed("Connection changed during shot recall."),
                    gimbalStage: .failed(reason: "Connection changed"),
                    lensOrZoomStage: .skipped(reason: "Aborted"),
                    summary: "Connection changed during shot recall.",
                    logStage: "aborted",
                    recordErrors: false
                )
            }
            switch reply {
            case .accepted:
                confirmCapability(.gimbalMoves)
                gimbalStage = .confirmed(detail: "Recentered")
            case .refused(let reason, _):
                let msg = "\(camera.nickname) refused gimbal recenter (\(reason))."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal failure"),
                    summary: msg,
                    logStage: "refused"
                )
            case .timedOut:
                let msg = "\(camera.nickname) timed out waiting for gimbal recenter ACK."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal timeout"),
                    summary: msg,
                    logStage: "timedOut"
                )
            case .notSent:
                let msg = "Unable to send gimbal recenter to \(camera.nickname)."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal failure"),
                    summary: msg,
                    logStage: "notSent"
                )
            }

        case .timedMove(let frame, let detail):
            gimbalStickMapping.noteAppMotion()
            guard sendControlFrameNoAck(frame, expectedGeneration: startGen) != nil else {
                let msg = "Unable to send timed gimbal move to \(camera.nickname)."
                return finish(
                    outcome: .failed(msg),
                    gimbalStage: .failed(reason: msg),
                    lensOrZoomStage: .skipped(reason: "Skipped after gimbal failure"),
                    summary: msg,
                    logStage: "notSent"
                )
            }
            gimbalStage = .sentNoAck(detail: detail)
        }

        // Stage 2: Optical lens / digital zoom (`0x02/0xB8` with DUML ACK verification).
        // Re-evaluate against the live capture context AFTER Stage 1 so color/mode/resolution
        // changes received during a recenter ACK wait are never bypassed.
        let stage2LensZoomPlan = evaluateLensZoomPlan()
        let lensOrZoomStage: ShotRecallStageStatus
        switch stage2LensZoomPlan {
        case .none(let reason):
            lensOrZoomStage = .skipped(reason: reason)

        case .blocked(let reason):
            lensOrZoomStage = .failed(reason: reason)

        case .setZoom(let targetFactor, let targetLens):
            // Re-verify link and recording command priority before sending Stage 2.
            guard currentGeneration == startGen, isShotRecallTokenCurrent(myRecallToken), hasHealthyDatalinkForControls else {
                return finish(
                    outcome: .failed("Connection changed during shot recall."),
                    gimbalStage: gimbalStage,
                    lensOrZoomStage: .failed(reason: "Connection changed"),
                    summary: "Connection changed during shot recall.",
                    logStage: "aborted",
                    recordErrors: false
                )
            }
            if isCommandInFlight || isTestingCapabilities {
                lensOrZoomStage = .failed(reason: "Yielded lens/zoom stage to active recording command.")
            } else if isInPlaybackMode || isPlaybackExitUncertain {
                lensOrZoomStage = .failed(reason: "Camera entered playback mode before lens/zoom switch.")
            } else if isZoomCommandInFlight {
                lensOrZoomStage = .failed(reason: "Another lens/zoom command is already in flight.")
            } else {
                let pendingStopID = featureProfile.lensAndZoom.matchingStop(forZoomFactor: targetFactor)?.id
                    ?? CameraZoomStopOption.digitalID(forZoomFactor: targetFactor)
                let myZoomToken = beginZoomCommand(
                    pendingOpticalLensID: targetLens?.id,
                    pendingZoomStopID: pendingStopID
                )
                defer {
                    endZoomCommand(token: myZoomToken)
                }

                let priorZoomRevision = currentZoomTelemetryRevision
                let zoomFrame = Commands.setZoom(factor: targetFactor)
                let zoomReply = await sendControlFrameAndAwaitReply(
                    zoomFrame,
                    expectedGeneration: startGen,
                    timeout: settingReplyTimeout
                )
                guard currentGeneration == startGen,
                      isZoomCommandTokenCurrent(myZoomToken),
                      isShotRecallTokenCurrent(myRecallToken)
                else {
                    return finish(
                        outcome: .failed("Connection changed during lens/zoom recall."),
                        gimbalStage: gimbalStage,
                        lensOrZoomStage: .failed(reason: "Connection changed"),
                        summary: "Connection changed during lens/zoom recall.",
                        logStage: "aborted",
                        recordErrors: false
                    )
                }

                switch zoomReply {
                case .accepted:
                    let reportedDuringWait: Double? = (currentZoomTelemetryRevision != priorZoomRevision)
                        ? rawCameraStatus.zoomFactor
                        : nil
                    if let reported = reportedDuringWait {
                        applyConfirmedZoomFactorReadback(reported, updateReportedZoomFactor: false)
                        confirmCapability(.switchLensOrZoom)
                        updateRequestedControlState {
                            $0.zoomFactor = nil
                            $0.opticalLensID = nil
                        }
                    } else {
                        // Do NOT overwrite camera-reported zoom/lens telemetry solely on 0x00 ACK.
                        armPendingZoomCapabilityConfirmation()
                        updateRequestedControlState {
                            $0.zoomFactor = targetFactor
                            $0.opticalLensID = targetLens?.id
                        }
                    }

                    if let reported = reportedDuringWait,
                       !doesReportedZoom(reported, matchTargetFactor: targetFactor, targetLens: targetLens)
                    {
                        setPendingActiveShotPreset(nil)
                        lensOrZoomStage = .failed(
                            reason: "\(camera.nickname) clamped zoom to \(OpticalLens.formatZoomLabel(reported)) (requested \(OpticalLens.formatZoomLabel(targetFactor)))."
                        )
                    } else if let reported = reportedDuringWait {
                        setPendingActiveShotPreset(nil)
                        let label = targetLens.map {
                            abs(reported - $0.zoomFactor) < 0.05
                                ? $0.displayLabel
                                : "\($0.displayLabel) / \(OpticalLens.formatZoomLabel(reported))"
                        } ?? OpticalLens.formatZoomLabel(reported)
                        lensOrZoomStage = .confirmed(detail: label)
                    } else {
                        setPendingActiveShotPreset(
                            DJITelemetryReducer.PendingShotPresetTarget(
                                presetID: normalized.id,
                                targetFactor: targetFactor,
                                targetLens: targetLens
                            )
                        )
                        let label = targetLens.map {
                            abs(targetFactor - $0.zoomFactor) < 0.05
                                ? $0.displayLabel
                                : "\($0.displayLabel) / \(OpticalLens.formatZoomLabel(targetFactor))"
                        } ?? OpticalLens.formatZoomLabel(targetFactor)
                        lensOrZoomStage = .acceptedAwaitingReadback(detail: label)
                    }

                case .refused(let reason, _):
                    lensOrZoomStage = .failed(
                        reason: "\(camera.nickname) refused zoom \(OpticalLens.formatZoomLabel(targetFactor)) (\(reason))."
                    )
                case .timedOut:
                    lensOrZoomStage = .failed(
                        reason: "\(camera.nickname) timed out waiting for lens/zoom ACK."
                    )
                case .notSent:
                    lensOrZoomStage = .failed(
                        reason: "Unable to send lens/zoom command to \(camera.nickname)."
                    )
                }
            }
        }

        // Compose structured outcome.
        if gimbalStage.isSuccess && lensOrZoomStage.isSuccess {
            var completedParts: [String] = []
            switch gimbalStage {
            case .confirmed(let detail), .acceptedAwaitingReadback(let detail), .sentNoAck(let detail):
                completedParts.append(detail)
            case .skipped, .failed:
                break
            }
            switch lensOrZoomStage {
            case .confirmed(let detail), .acceptedAwaitingReadback(let detail), .sentNoAck(let detail):
                completedParts.append(detail)
            case .skipped, .failed:
                break
            }
            let detailSuffix = completedParts.isEmpty ? "" : " (\(completedParts.joined(separator: " · ")))"
            let summary = "Recalled \(normalized.name)\(detailSuffix)"
            let stageTag: String = {
                if case .acceptedAwaitingReadback = lensOrZoomStage { return "acceptedAwaitingReadback" }
                if case .confirmed = lensOrZoomStage { return "confirmed" }
                if case .confirmed = gimbalStage { return "confirmed" }
                return "sentNoAck"
            }()
            return finish(
                outcome: .succeeded,
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensOrZoomStage,
                summary: summary,
                logStage: stageTag
            )
        }

        let gimbalRan: Bool = switch gimbalStage {
        case .confirmed, .acceptedAwaitingReadback, .sentNoAck: true
        case .skipped, .failed: false
        }
        if gimbalRan && !lensOrZoomStage.isSuccess {
            let reason = "Gimbal moved for \(normalized.name), but lens/zoom failed: \(lensOrZoomStage.detailText)"
            return finish(
                outcome: .partialSuccess(reason),
                gimbalStage: gimbalStage,
                lensOrZoomStage: lensOrZoomStage,
                summary: reason,
                logStage: "partialSuccess"
            )
        }

        let failureReason = !lensOrZoomStage.isSuccess ? lensOrZoomStage.detailText : gimbalStage.detailText
        return finish(
            outcome: .failed(failureReason),
            gimbalStage: gimbalStage,
            lensOrZoomStage: lensOrZoomStage,
            summary: failureReason,
            logStage: "failed"
        )
    }
}
