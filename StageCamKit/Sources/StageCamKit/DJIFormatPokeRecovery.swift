import Foundation
import OpenCineCameraVocabulary
import OpenCineCore
import OpenCineDJI

/// Pure value-type state machine and policy helpers for Pocket 3 first-picture format-poke
/// recovery and #159 warm-preview / stall recovery retry budgets.
///
/// Hard safety guarantees preserved:
/// - Never selects unverified hardcoded fallback formats when `camcap_video_format` is absent.
/// - Tracks `unresolvedFormatPoke` across disconnects/reconnects (downgrading to `.restoreFailed`)
///   until fresh `cam_video_param_v2` telemetry confirms `originalFormat`.
/// - Enforces bounded restore retry count (`UnresolvedFormatPokeState.maxRestoreRetries`) and
///   identity/host binding so a reassigned manual-IP camera never receives a prior camera's restore.
/// - Resets warm-preview prime budget ONLY after continuous sustained decoded output spanning the
///   configured window with no >= 5 s output gap.
public struct DJIFormatPokeRecovery: Equatable, Sendable {
    public enum KickTransition: Equatable, Sendable {
        case proceedToSettle
        case timedOut(errorMessage: String)
        case disconnectedAfterTransmit
        case rejectedOrNotSent
    }

    public enum RestoreReplyTransition: Equatable, Sendable {
        case acknowledgedAwaitingTelemetry
        case failed(errorMessage: String?)
    }

    public enum ReadbackTransition: Equatable, Sendable {
        case unchanged
        case confirmedOriginal(VideoFormat)
        case mismatchedScheduledRetry(reported: VideoFormat, expected: VideoFormat)
    }

    public var unresolvedFormatPoke: DJIStationSession.UnresolvedFormatPokeState?
    public var restoreAckedAt: MonotonicInstant?
    public var didFirstPictureFormatPoke = false
    public var liveViewRecoveryAttempts = 0
    public var warmNeedsPrime = false
    public var warmPrimeAttempts = 0
    public var warmHealthyOutputStartedAt: MonotonicInstant?
    public var lastWarmHealthyOutputAt: MonotonicInstant?
    public var lastLiveViewEnableAt: MonotonicInstant?
    public var lastLiveViewPresentationAttachedAt: MonotonicInstant?
    public var lastManualLiveViewRefreshAt: MonotonicInstant?
    /// Set when reference loss occurred while recording on a no-periodic-IDR stream so the
    /// session triggers a single safe `09/A8` keyframe refresh once recording confirms stopped.
    public var pendingPostRecordingPreviewRefresh = false

    public init() {}

    public var hasUnresolvedFormatPoke: Bool { unresolvedFormatPoke != nil }

    /// Selects a verified alternative video format strictly from camera-advertised
    /// `camcap_video_format` pairs, disabling unverified hardcoded fallback formats.
    /// Requires both `original` and a distinct alternative format to appear in `advertised`.
    public static func selectVerifiedFirstPictureKickFormat(
        from original: VideoFormat,
        advertised: [VideoFormat]
    ) -> VideoFormat? {
        guard !advertised.isEmpty, advertised.contains(original) else { return nil }
        let candidate = VideoFormat.firstPictureEncoderKick(from: original, available: advertised)
        guard candidate != original, advertised.contains(candidate) else { return nil }
        return candidate
    }

    /// Resolves the camera's true original recording format before poking. Rejects recovery if
    /// latest telemetry frame rate is unknown so older cached `status.fps` is never fabricated.
    public static func resolveOriginalFormat(
        from status: CameraStatus,
        telemetryFrameRate: Double?
    ) -> VideoFormat? {
        guard telemetryFrameRate != nil else { return nil }
        if let vf = status.videoFormat {
            return vf.frameRate.fps > 0 ? vf : nil
        }
        if let res = status.videoResolution, let fps = VideoFrameRate.fromFps(status.fps), fps.fps > 0 {
            return VideoFormat(resolution: res, frameRate: fps)
        }
        return nil
    }

    /// Arms `unresolvedFormatPoke` BEFORE transmitting the kick packet over UDP so a link drop
    /// before the ACK arrives still preserves the Start-blocking guard across reconnect.
    public mutating func beginKick(
        original: VideoFormat,
        kick: VideoFormat,
        shootingMode: ShootingMode,
        stationIdentity: Data?,
        hostAtKick: String?
    ) {
        didFirstPictureFormatPoke = true
        unresolvedFormatPoke = DJIStationSession.UnresolvedFormatPokeState(
            originalFormat: original,
            kickFormat: kick,
            shootingMode: shootingMode,
            phase: .kickedAwaitingRestore,
            restoreCommandAcknowledged: false,
            restoreRetryAttempts: 0,
            stationIdentity: stationIdentity,
            hostAtKick: hostAtKick
        )
        restoreAckedAt = nil
    }

    internal mutating func handleKickOutcome(
        outcome: DJIStationSession.SettingReplyOutcome,
        transmitted: Bool,
        sameGeneration: Bool,
        nickname: String
    ) -> KickTransition {
        switch outcome {
        case .accepted:
            return .proceedToSettle
        case .timedOut:
            if sameGeneration, var pending = unresolvedFormatPoke {
                pending.phase = .restoreFailed
                pending.restoreCommandAcknowledged = false
                unresolvedFormatPoke = pending
                let msg = "\(nickname) preview recovery kick to \(pending.kickFormat.chipLabel) timed out; waiting for format confirmation of \(pending.originalFormat.chipLabel)."
                return .timedOut(errorMessage: msg)
            }
            return .disconnectedAfterTransmit
        case .notSent where transmitted:
            if var pending = unresolvedFormatPoke, pending.phase != .restoreFailed {
                pending.phase = .restoreFailed
                pending.restoreCommandAcknowledged = false
                unresolvedFormatPoke = pending
            }
            return .disconnectedAfterTransmit
        case .refused, .notSent:
            if sameGeneration {
                unresolvedFormatPoke = nil
                restoreAckedAt = nil
            }
            return .rejectedOrNotSent
        }
    }

    /// Marks restoration deferred (e.g. physical REC started, mode changed, or link dropped during
    /// settle) while keeping Start blocked until restoration completes and telemetry confirms.
    public mutating func markRestoreDeferred(
        isRecording: Bool,
        nickname: String
    ) -> String? {
        guard var pending = unresolvedFormatPoke else { return nil }
        pending.phase = .restoreFailed
        pending.restoreCommandAcknowledged = false
        unresolvedFormatPoke = pending
        restoreAckedAt = nil
        if isRecording {
            return "\(nickname) started recording before preview format recovery could restore \(pending.originalFormat.chipLabel)."
        }
        return nil
    }

    public mutating func beginRestoreAttempt() {
        guard var pending = unresolvedFormatPoke else { return }
        pending.phase = .restoringAwaitingTelemetry
        unresolvedFormatPoke = pending
        restoreAckedAt = nil
    }

    public mutating func handleRestoreReply(
        accepted: Bool,
        isRetry: Bool,
        failureDescription: String,
        nickname: String,
        at currentNow: MonotonicInstant
    ) -> RestoreReplyTransition {
        if accepted {
            if var pending = unresolvedFormatPoke {
                pending.restoreCommandAcknowledged = true
                unresolvedFormatPoke = pending
                restoreAckedAt = currentNow
            }
            return .acknowledgedAwaitingTelemetry
        } else {
            let originalLabel = unresolvedFormatPoke?.originalFormat.chipLabel ?? "original format"
            let kickLabel = unresolvedFormatPoke?.kickFormat.chipLabel ?? "kick format"
            if var pending = unresolvedFormatPoke {
                pending.phase = .restoreFailed
                pending.restoreCommandAcknowledged = false
                pending.restoreRetryAttempts += 1
                unresolvedFormatPoke = pending
                restoreAckedAt = nil
            }
            let message: String? = isRetry
                ? nil
                : "\(nickname) preview recovery changed format to \(kickLabel) and failed to restore \(originalLabel) (\(failureDescription))."
            return .failed(errorMessage: message)
        }
    }

    /// Reconciles fresh `cam_video_param_v2` telemetry against an unresolved format poke.
    /// Clears `unresolvedFormatPoke` ONLY when exact incoming format matches `originalFormat`.
    public mutating func reconcileVideoParamReadback(
        exactIncomingFormat: VideoFormat
    ) -> ReadbackTransition {
        guard var pending = unresolvedFormatPoke,
              pending.phase != .kickedAwaitingRestore
        else { return .unchanged }

        if exactIncomingFormat == pending.originalFormat {
            let confirmed = pending.originalFormat
            unresolvedFormatPoke = nil
            restoreAckedAt = nil
            return .confirmedOriginal(confirmed)
        }

        if pending.phase == .restoringAwaitingTelemetry, pending.restoreCommandAcknowledged {
            let expected = pending.originalFormat
            pending.phase = .restoreFailed
            pending.restoreCommandAcknowledged = false
            pending.restoreRetryAttempts += 1
            unresolvedFormatPoke = pending
            restoreAckedAt = nil
            return .mismatchedScheduledRetry(reported: exactIncomingFormat, expected: expected)
        }

        return .unchanged
    }

    /// Expires an acknowledged restore awaiting `cam_video_param_v2` readback past `timeout` so the
    /// keepalive loop can schedule a bounded retry.
    @discardableResult
    public mutating func expireRestoreReadbackIfNeeded(
        at currentNow: MonotonicInstant,
        timeout: Duration
    ) -> Bool {
        guard var pending = unresolvedFormatPoke,
              pending.phase == .restoringAwaitingTelemetry,
              pending.restoreCommandAcknowledged,
              let ackedAt = restoreAckedAt,
              (currentNow - ackedAt) >= timeout
        else { return false }

        pending.phase = .restoreFailed
        pending.restoreCommandAcknowledged = false
        pending.restoreRetryAttempts += 1
        unresolvedFormatPoke = pending
        restoreAckedAt = nil
        return true
    }

    /// Evaluates whether a deferred/failed format-poke restore is eligible for bounded retry on
    /// the current link/mode/identity.
    public func retryCandidateIfSafe(
        currentShootingMode: ShootingMode?,
        availableFormats: [VideoFormat],
        currentStationIdentity: Data?,
        currentHost: String?
    ) -> DJIStationSession.UnresolvedFormatPokeState? {
        guard let pending = unresolvedFormatPoke,
              pending.phase == .restoreFailed,
              pending.restoreRetryAttempts < DJIStationSession.UnresolvedFormatPokeState.maxRestoreRetries,
              currentShootingMode == pending.shootingMode,
              availableFormats.contains(pending.originalFormat)
        else { return nil }

        let identityMatches: Bool
        if let expectedIdentity = pending.stationIdentity {
            identityMatches = (currentStationIdentity == expectedIdentity)
        } else if let expectedHost = pending.hostAtKick {
            identityMatches = (currentHost == expectedHost)
        } else {
            identityMatches = false
        }
        return identityMatches ? pending : nil
    }

    /// Clears `unresolvedFormatPoke` when a manual-IP camera without verified identity is
    /// reassigned to a different host so the prior camera's restore is never sent to a new host.
    @discardableResult
    public mutating func clearUnresolvedForReassignedManualHost() -> Bool {
        guard unresolvedFormatPoke != nil else { return false }
        unresolvedFormatPoke = nil
        restoreAckedAt = nil
        return true
    }

    // MARK: - #159 Warm Preview & Stall Recovery Helpers

    public mutating func recordWarmHealthyOutputTick(at tickNow: MonotonicInstant) {
        if let prev = lastWarmHealthyOutputAt, (tickNow - prev) >= .seconds(5) {
            warmHealthyOutputStartedAt = tickNow
        } else if warmHealthyOutputStartedAt == nil {
            warmHealthyOutputStartedAt = tickNow
        }
        lastWarmHealthyOutputAt = tickNow
    }

    public mutating func clearWarmHealthyWindow() {
        warmHealthyOutputStartedAt = nil
        lastWarmHealthyOutputAt = nil
    }

    /// Resets warm-prime and first-picture-poke retry caps once continuous decoded output has
    /// lasted for `resetWindow` without a >= 5 s gap. Returns `true` if `warmPrimeAttempts` reset.
    @discardableResult
    public mutating func maybeResetWarmPrimeBudgetIfSustained(
        usesContinuousWarmPreview: Bool,
        hasWarmDecodedOutput: Bool,
        lastFrameAt: MonotonicInstant?,
        resetWindow: Duration,
        at currentNow: MonotonicInstant
    ) -> Bool {
        guard usesContinuousWarmPreview,
              (warmPrimeAttempts > 0 || (didFirstPictureFormatPoke && !hasUnresolvedFormatPoke)),
              hasWarmDecodedOutput,
              let healthyStart = warmHealthyOutputStartedAt,
              let lastFrame = lastFrameAt
        else { return false }

        let requiredWindow = max(Duration.milliseconds(1), resetWindow)
        guard (lastFrame - healthyStart) >= requiredWindow,
              (currentNow - lastFrame) < .seconds(5)
        else { return false }

        let resetWarmAttempts = warmPrimeAttempts > 0
        warmPrimeAttempts = 0
        if !hasUnresolvedFormatPoke {
            didFirstPictureFormatPoke = false
        }
        warmHealthyOutputStartedAt = currentNow
        lastWarmHealthyOutputAt = currentNow
        return resetWarmAttempts
    }

    /// Enforces the 2 s manual refresh cooldown and resets recovery counters for an operator tap.
    public mutating func tryBeginManualRefresh(at currentNow: MonotonicInstant) -> Bool {
        if let lastManual = lastManualLiveViewRefreshAt, (currentNow - lastManual) < .seconds(2) {
            return false
        }
        lastManualLiveViewRefreshAt = currentNow
        liveViewRecoveryAttempts = 1
        didFirstPictureFormatPoke = false
        warmNeedsPrime = false
        warmHealthyOutputStartedAt = nil
        lastWarmHealthyOutputAt = nil
        lastLiveViewEnableAt = currentNow
        lastLiveViewPresentationAttachedAt = nil
        pendingPostRecordingPreviewRefresh = false
        return true
    }

    public mutating func resetForPresentationDetach() {
        lastLiveViewPresentationAttachedAt = nil
        lastManualLiveViewRefreshAt = nil
        liveViewRecoveryAttempts = 0
        didFirstPictureFormatPoke = false
        pendingPostRecordingPreviewRefresh = false
    }

    public mutating func resetForAdopt(usesContinuousWarmPreview: Bool) {
        if usesContinuousWarmPreview {
            warmNeedsPrime = true
            warmPrimeAttempts = 0
            warmHealthyOutputStartedAt = nil
            lastWarmHealthyOutputAt = nil
        }
    }

    /// Resets connection-scoped preview/poke timers on datalink teardown while preserving any
    /// `unresolvedFormatPoke` in `.restoreFailed` across disconnects/reconnects.
    public mutating func resetForTeardown() {
        lastLiveViewEnableAt = nil
        lastLiveViewPresentationAttachedAt = nil
        lastManualLiveViewRefreshAt = nil
        liveViewRecoveryAttempts = 0
        didFirstPictureFormatPoke = false
        pendingPostRecordingPreviewRefresh = false
        if var pendingPoke = unresolvedFormatPoke {
            pendingPoke.phase = .restoreFailed
            pendingPoke.restoreCommandAcknowledged = false
            unresolvedFormatPoke = pendingPoke
        }
        restoreAckedAt = nil
        warmNeedsPrime = false
        warmPrimeAttempts = 0
        warmHealthyOutputStartedAt = nil
        lastWarmHealthyOutputAt = nil
    }
}
