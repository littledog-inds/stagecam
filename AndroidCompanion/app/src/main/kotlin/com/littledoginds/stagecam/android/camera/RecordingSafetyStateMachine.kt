package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.ClockSyncEstimate
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneCameraStatus
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PhoneNodePlatform
import com.littledoginds.stagecam.android.protocol.PhoneThermalState
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import com.littledoginds.stagecam.android.protocol.TakeIdentityPayload
import java.util.UUID
import kotlin.math.max

/**
 * Pure-Kotlin crash-safe segment roll policy for fragmented/segmented MP4 writers.
 *
 * Rolls cleanly onto a new `MediaMuxer` segment at the first IDR keyframe after
 * `fragmentIntervalSeconds` so battery loss or process kill preserves footage up to
 * the last finalized segment.
 */
class SegmentRollPolicy(
    fragmentIntervalSeconds: Double = StageCamProtocol.DEFAULT_FRAGMENT_INTERVAL_SECONDS,
) {
    val fragmentIntervalSeconds: Double = fragmentIntervalSeconds.coerceIn(1.0, 10.0)
    val fragmentIntervalUs: Long = (this.fragmentIntervalSeconds * 1_000_000.0).toLong()

    var currentSegmentIndex: Int = 0
        private set
    private var segmentStartPtsUs: Long? = null
    private val finalizedSegmentsInternal = mutableListOf<String>()

    val finalizedSegments: List<String>
        get() = finalizedSegmentsInternal.toList()

    fun reset() {
        currentSegmentIndex = 0
        segmentStartPtsUs = null
        finalizedSegmentsInternal.clear()
    }

    /**
     * Returns `true` when the muxer should finalize the current segment and open the next one
     * BEFORE writing this sample (strictly gated on IDR keyframe alignment).
     */
    fun shouldRollBeforeSample(isKeyFrame: Boolean, presentationTimeUs: Long): Boolean {
        val startPts = segmentStartPtsUs
        if (startPts == null) {
            segmentStartPtsUs = presentationTimeUs
            return false
        }
        if (!isKeyFrame) return false
        return (presentationTimeUs - startPts) >= fragmentIntervalUs
    }

    fun markSegmentFinalized(segmentFileName: String, nextSegmentStartPtsUs: Long) {
        if (segmentFileName.isNotEmpty() && finalizedSegmentsInternal.lastOrNull() != segmentFileName) {
            finalizedSegmentsInternal += segmentFileName
        }
        currentSegmentIndex += 1
        segmentStartPtsUs = nextSegmentStartPtsUs
    }

    fun advanceAfterFailedRoll(nextSegmentStartPtsUs: Long) {
        currentSegmentIndex += 1
        segmentStartPtsUs = nextSegmentStartPtsUs
    }

    fun markFinalSegmentClosed(segmentFileName: String) {
        if (segmentFileName.isNotEmpty() && finalizedSegmentsInternal.lastOrNull() != segmentFileName) {
            finalizedSegmentsInternal += segmentFileName
        }
    }
}

data class CommandOutcome(
    val accepted: Boolean,
    val errorCode: String? = null,
    val message: String? = null,
    val status: PhoneCameraStatus,
    val statusRevision: Long = 0L,
)

data class VersionedStatus(
    val status: PhoneCameraStatus,
    val revision: Long,
)

data class TelemetrySnapshot(
    val batteryPercent: Int? = null,
    val isCharging: Boolean? = null,
    val storageFreeMB: Int? = null,
    val storageTotalMB: Int? = null,
    val recordRemainingSeconds: Int? = null,
    val thermalState: PhoneThermalState = PhoneThermalState.NOMINAL,
    val audioLeftDBFS: Double? = null,
    val audioRightDBFS: Double? = null,
)

data class PreviewDemand(
    val enabled: Boolean,
    val maxFPS: Int = 0,
    val maxWidth: Int = 0,
    val jpegQuality: Double = 0.45,
)

enum class PreviewApplyResult {
    /** Preview frames are actively produced by the capture pipeline. */
    ACTIVE,
    /** Preview delivery is stopped (no active demand or paused). */
    STOPPED,
    /**
     * Cannot attach a new preview surface mid-recording without disrupting capture;
     * preview is deferred until recording stops.
     */
    DEFERRED_WHILE_RECORDING,
    /** Camera hardware is unavailable or failed to configure preview output. */
    UNAVAILABLE,
}

/**
 * Pure-Kotlin Camera Node state machine enforcing all StageCam hard safety invariants:
 * - `startRecording` and `stopRecording` are strictly separate idempotent commands (NEVER toggles).
 * - Controller disconnect or server stop NEVER stops an active recording.
 * - `stopRecording(expectedTakeID)` rejects mismatches with `"take_mismatch"`.
 * - `startRecording(requireStopped = true)` rejects an active take with `"already_recording"`.
 * - `selectLens` and `setFormat` are rejected with `"recording_active"` while recording.
 * - Hardware I/O runs OUTSIDE the state lock so `currentStatus()` and 1 Hz telemetry never stall
 *   during slow Camera2/MediaCodec transitions, while concurrent conflicting commands get `"busy"`.
 */
class RecordingSafetyStateMachine(
    val nodeID: String = UUID.randomUUID().toString().uppercase(),
    val deviceName: String,
    val modelName: String,
    val osVersion: String,
    availableLenses: List<PhoneLensDescriptor>,
    initialLens: PhoneCameraLens = PhoneCameraLens.WIDE,
    initialResolution: PresetResolution = PresetResolution.P4K,
    initialFrameRate: Int = 30,
    val movieFragmentIntervalSeconds: Double = StageCamProtocol.DEFAULT_FRAGMENT_INTERVAL_SECONDS,
    val containerFormat: String = "mp4-segmented",
    initialVideoCodec: String = "hevc",
    private val clockNowMs: () -> Long = { System.currentTimeMillis() },
    private val takeIdFactory: () -> String = { UUID.randomUUID().toString().uppercase() },
) {
    private val lock = Any()
    private val lenses: List<PhoneLensDescriptor> = availableLenses.ifEmpty {
        listOf(PhoneLensDescriptor(lens = PhoneCameraLens.WIDE, displayLabel = "1x", zoomFactor = 1.0))
    }

    private var activeLens: PhoneCameraLens =
        if (lenses.any { it.lens == initialLens }) initialLens else lenses.first().lens
    private var resolution: PresetResolution = initialResolution
    private var frameRate: Int = initialFrameRate
    private var videoCodec: String = initialVideoCodec
    private var isRecording: Boolean = false
    private var isTransitionInFlight: Boolean = false
    private var recordingStartedAtMs: Long? = null
    private var activeTakeID: String? = null
    private var serverPort: Int = StageCamProtocol.DEFAULT_PORT
    private var telemetry: TelemetrySnapshot = TelemetrySnapshot()
    private var clockSyncEstimate: ClockSyncEstimate? = null
    private var activeTakeIdentity: TakeIdentityMetadata? = null
    private var activeTakeCues: List<TakeCueEntry> = emptyList()
    private var isPreviewStreaming: Boolean = false
    private var previewHardwareBlocked: Boolean = false
    private var requireHardwarePreviewConfirmation: Boolean = false
    private var statusRevision: Long = 0L
    private val clientPreviewRequests = LinkedHashMap<String, PreviewDemand>()

    /**
     * When enabled (used by [com.littledoginds.stagecam.android.network.StageCamNodeServer]),
     * [isPreviewStreaming] only transitions to `true` after [applyPreviewHardwareResult] receives
     * [PreviewApplyResult.ACTIVE], so periodic telemetry can never falsely claim live preview
     * during slow or failed Camera2 session configuration.
     */
    fun setRequireHardwarePreviewConfirmation(required: Boolean) = synchronized(lock) {
        requireHardwarePreviewConfirmation = required
        if (required && !isPreviewStreaming) {
            previewHardwareBlocked = true
        }
    }

    fun updateServerPort(port: Int) = synchronized(lock) {
        if (port > 0) {
            serverPort = port
            statusRevision += 1L
        }
    }

    fun updateVideoCodec(codecLabel: String) = synchronized(lock) {
        if (codecLabel.isNotBlank()) {
            videoCodec = codecLabel
            statusRevision += 1L
        }
    }

    fun updateTelemetry(snapshot: TelemetrySnapshot): PreviewDemand = synchronized(lock) {
        telemetry = snapshot
        statusRevision += 1L
        recomputePreviewDemandLocked()
    }

    fun currentPreviewDemand(): PreviewDemand = synchronized(lock) {
        recomputePreviewDemandLocked()
    }

    fun isPreviewStreamingNow(): Boolean = synchronized(lock) {
        isPreviewStreaming && telemetry.thermalState != PhoneThermalState.CRITICAL
    }

    fun applyPreviewHardwareResult(result: PreviewApplyResult) = synchronized(lock) {
        when (result) {
            PreviewApplyResult.ACTIVE -> {
                previewHardwareBlocked = false
                isPreviewStreaming = clientPreviewRequests.isNotEmpty() &&
                    telemetry.thermalState != PhoneThermalState.CRITICAL
            }
            PreviewApplyResult.STOPPED -> {
                previewHardwareBlocked = false
                isPreviewStreaming = false
            }
            PreviewApplyResult.DEFERRED_WHILE_RECORDING,
            PreviewApplyResult.UNAVAILABLE -> {
                previewHardwareBlocked = true
                isPreviewStreaming = false
            }
        }
        statusRevision += 1L
    }

    fun updateClockSyncEstimate(estimate: ClockSyncEstimate?) = synchronized(lock) {
        clockSyncEstimate = estimate
        statusRevision += 1L
    }

    /**
     * Records a passive low-confidence clock estimate ONLY when no verified estimate is present,
     * ensuring one-way ping timestamps never overwrite a verified 4-timestamp NTP/PTP sync.
     */
    fun updateClockSyncEstimateIfUnverified(estimate: ClockSyncEstimate) = synchronized(lock) {
        val existing = clockSyncEstimate
        if (existing == null || existing.source == ClockSyncEstimate.SOURCE_ONE_WAY_ESTIMATE ||
            existing.source == ClockSyncEstimate.SOURCE_LOCAL_CLOCK
        ) {
            clockSyncEstimate = estimate
            statusRevision += 1L
        }
    }

    fun currentClockSyncEstimate(): ClockSyncEstimate? = synchronized(lock) {
        clockSyncEstimate
    }

    fun currentClockSyncObservation(nowUtcMs: Long = clockNowMs()): ClockSyncObservation? = synchronized(lock) {
        clockSyncEstimate?.toObservation(fallbackObservedAtUtcMs = nowUtcMs)
    }

    fun updateTakeIdentity(payload: TakeIdentityPayload?): TakeIdentityMetadata? = synchronized(lock) {
        val sanitized = TakeMetadataSanitizer.sanitizeIdentity(payload, fallbackDeviceLabel = deviceName)
        activeTakeIdentity = TakeMetadataSanitizer.mergeIdentity(activeTakeIdentity, sanitized)
        activeTakeIdentity
    }

    fun currentTakeIdentity(): TakeIdentityMetadata? = synchronized(lock) {
        activeTakeIdentity
    }

    fun activeCues(): List<TakeCueEntry> = synchronized(lock) {
        activeTakeCues
    }

    /**
     * Idempotently records a live cue by UUID while recording is active.
     * Rejects when stopped (never starts recording) and deduplicates retried UUID packets.
     */
    fun recordCue(payload: TakeCuePayload): CommandOutcome = synchronized(lock) {
        if (!isRecording) {
            return CommandOutcome(
                accepted = false,
                errorCode = "not_recording",
                message = "Cannot add cue when camera is not recording.",
                status = currentStatusLocked(),
                statusRevision = statusRevision,
            )
        }
        val nowMs = clockNowMs()
        val started = recordingStartedAtMs ?: nowMs
        val fallbackElapsed = max(0.0, (nowMs - started) / 1000.0)
        val before = activeTakeCues
        val merged = TakeMetadataSanitizer.mergeCueIdempotent(
            existing = before,
            payload = payload,
            fallbackTimestampUtcMs = nowMs,
            fallbackElapsedSeconds = fallbackElapsed,
        )
        if (merged == before && before.none { it.id.equals(payload.id.trim(), ignoreCase = true) }) {
            return CommandOutcome(
                accepted = false,
                errorCode = "invalid_cue",
                message = "Cue must carry a valid UUID and non-empty label.",
                status = currentStatusLocked(),
                statusRevision = statusRevision,
            )
        }
        activeTakeCues = merged
        CommandOutcome(
            accepted = true,
            status = currentStatusLocked(),
            statusRevision = statusRevision,
        )
    }

    fun currentStatus(): PhoneCameraStatus = synchronized(lock) {
        currentStatusLocked()
    }

    fun currentVersionedStatus(): VersionedStatus = synchronized(lock) {
        VersionedStatus(status = currentStatusLocked(), revision = statusRevision)
    }

    private fun currentStatusLocked(): PhoneCameraStatus {
        val elapsedSeconds = if (isRecording) {
            val started = recordingStartedAtMs ?: clockNowMs()
            max(0, ((clockNowMs() - started) / 1000L).toInt())
        } else {
            null
        }
        return PhoneCameraStatus(
            nodeID = nodeID,
            deviceName = deviceName,
            modelName = modelName,
            osVersion = osVersion,
            isRecording = isRecording,
            recordingElapsedSeconds = elapsedSeconds,
            activeTakeID = if (isRecording) activeTakeID else null,
            activeLens = activeLens,
            availableLenses = lenses,
            resolution = resolution,
            frameRate = frameRate.toDouble(),
            movieFragmentIntervalSeconds = movieFragmentIntervalSeconds,
            batteryPercent = telemetry.batteryPercent,
            isCharging = telemetry.isCharging,
            storageFreeMB = telemetry.storageFreeMB,
            storageTotalMB = telemetry.storageTotalMB,
            recordRemainingSeconds = telemetry.recordRemainingSeconds,
            thermalState = telemetry.thermalState,
            timecode = null,
            audioLeftDBFS = telemetry.audioLeftDBFS,
            audioRightDBFS = telemetry.audioRightDBFS,
            isPreviewStreaming = isPreviewStreaming && telemetry.thermalState != PhoneThermalState.CRITICAL,
            serverPort = serverPort,
            platform = PhoneNodePlatform.ANDROID,
            clockOffsetMs = clockSyncEstimate?.offsetMs,
            clockUncertaintyMs = clockSyncEstimate?.uncertaintyMs,
            containerFormat = containerFormat,
            videoCodec = videoCodec,
        )
    }

    /**
     * Explicit START — never toggles/stops an active recording.
     */
    fun startRecording(
        requireStopped: Boolean = false,
        startHardware: (takeID: String) -> Result<Unit> = { Result.success(Unit) },
    ): CommandOutcome {
        val newTakeID: String = synchronized(lock) {
            if (isTransitionInFlight) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "busy",
                    message = "Recording transition in progress.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            if (isRecording) {
                return if (requireStopped) {
                    CommandOutcome(
                        accepted = false,
                        errorCode = "already_recording",
                        message = "Camera is already recording.",
                        status = currentStatusLocked(),
                        statusRevision = statusRevision,
                    )
                } else {
                    CommandOutcome(
                        accepted = true,
                        message = "Already recording.",
                        status = currentStatusLocked(),
                        statusRevision = statusRevision,
                    )
                }
            }
            isTransitionInFlight = true
            takeIdFactory()
        }

        val hardwareResult = runCatching { startHardware(newTakeID) }
            .fold(onSuccess = { it }, onFailure = { Result.failure(it) })

        return synchronized(lock) {
            isTransitionInFlight = false
            hardwareResult.fold(
                onSuccess = {
                    isRecording = true
                    activeTakeID = newTakeID
                    recordingStartedAtMs = clockNowMs()
                    activeTakeCues = emptyList()
                    statusRevision += 1L
                    CommandOutcome(accepted = true, status = currentStatusLocked(), statusRevision = statusRevision)
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "recorder_start_failed",
                        message = error.message ?: "Failed to start local recording.",
                        status = currentStatusLocked(),
                        statusRevision = statusRevision,
                    )
                },
            )
        }
    }

    /**
     * Explicit STOP — never toggles/starts when already stopped, and checks [expectedTakeID]
     * when supplied so a stale Stop can never interrupt a newer take.
     */
    fun stopRecording(
        expectedTakeID: String? = null,
        stopHardware: () -> Result<Unit> = { Result.success(Unit) },
    ): CommandOutcome {
        synchronized(lock) {
            if (isTransitionInFlight) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "busy",
                    message = "Recording transition in progress.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            if (!isRecording) {
                return CommandOutcome(
                    accepted = true,
                    message = "Already stopped.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            if (expectedTakeID != null && !expectedTakeID.equals(activeTakeID, ignoreCase = true)) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "take_mismatch",
                    message = "Active take changed; refresh status before stopping.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            isTransitionInFlight = true
        }

        val hardwareResult = runCatching { stopHardware() }
            .fold(onSuccess = { it }, onFailure = { Result.failure(it) })

        return synchronized(lock) {
            isTransitionInFlight = false
            hardwareResult.fold(
                onSuccess = {
                    isRecording = false
                    activeTakeID = null
                    recordingStartedAtMs = null
                    activeTakeCues = emptyList()
                    statusRevision += 1L
                    CommandOutcome(accepted = true, status = currentStatusLocked(), statusRevision = statusRevision)
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "recorder_stop_failed",
                        message = error.message ?: "Failed to stop local recording.",
                        status = currentStatusLocked(),
                        statusRevision = statusRevision,
                    )
                },
            )
        }
    }

    fun selectLens(
        lens: PhoneCameraLens,
        applyHardwareLens: (PhoneLensDescriptor) -> Result<Unit> = { Result.success(Unit) },
    ): CommandOutcome {
        val descriptor: PhoneLensDescriptor = synchronized(lock) {
            if (isRecording) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "recording_active",
                    message = "Stop recording before switching physical lenses.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            if (isTransitionInFlight) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "busy",
                    message = "Another camera transition is in progress.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            val found = lenses.firstOrNull { it.lens == lens }
                ?: return CommandOutcome(
                    accepted = false,
                    errorCode = "lens_unavailable",
                    message = "Requested lens $lens is not available on this Android camera.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            isTransitionInFlight = true
            found
        }

        val result = runCatching { applyHardwareLens(descriptor) }
            .fold(onSuccess = { it }, onFailure = { Result.failure(it) })

        return synchronized(lock) {
            isTransitionInFlight = false
            result.fold(
                onSuccess = {
                    activeLens = lens
                    statusRevision += 1L
                    CommandOutcome(accepted = true, status = currentStatusLocked(), statusRevision = statusRevision)
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "lens_switch_failed",
                        message = error.message ?: "Failed to switch physical lens.",
                        status = currentStatusLocked(),
                        statusRevision = statusRevision,
                    )
                },
            )
        }
    }

    fun setFormat(
        newResolution: PresetResolution,
        newFrameRate: Int,
        applyHardwareFormat: (PresetResolution, Int) -> Result<Unit> = { _, _ -> Result.success(Unit) },
    ): CommandOutcome {
        synchronized(lock) {
            if (isRecording) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "recording_active",
                    message = "Stop recording before changing video format.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            if (isTransitionInFlight) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "busy",
                    message = "Another camera transition is in progress.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            if (newFrameRate !in setOf(24, 25, 30, 50, 60)) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "unsupported_format",
                    message = "Unsupported frame rate: $newFrameRate fps.",
                    status = currentStatusLocked(),
                    statusRevision = statusRevision,
                )
            }
            isTransitionInFlight = true
        }

        val result = runCatching { applyHardwareFormat(newResolution, newFrameRate) }
            .fold(onSuccess = { it }, onFailure = { Result.failure(it) })

        return synchronized(lock) {
            isTransitionInFlight = false
            result.fold(
                onSuccess = {
                    resolution = newResolution
                    frameRate = newFrameRate
                    statusRevision += 1L
                    CommandOutcome(accepted = true, status = currentStatusLocked(), statusRevision = statusRevision)
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "unsupported_format",
                        message = error.message ?: "Failed to apply video format.",
                        status = currentStatusLocked(),
                        statusRevision = statusRevision,
                    )
                },
            )
        }
    }

    fun setClientPreview(
        clientId: String,
        enabled: Boolean,
        maxFPS: Int = 5,
        maxWidth: Int = 640,
        jpegQuality: Double = 0.45,
    ): PreviewDemand = synchronized(lock) {
        if (enabled) {
            clientPreviewRequests[clientId] = PreviewDemand(
                enabled = true,
                maxFPS = maxFPS.coerceIn(1, 15),
                maxWidth = maxWidth.coerceIn(240, 960),
                jpegQuality = jpegQuality.coerceIn(0.2, 0.8),
            )
        } else {
            clientPreviewRequests.remove(clientId)
        }
        recomputePreviewDemandLocked()
    }

    /**
     * HARD SAFETY RULE: Controller disconnect NEVER stops an active recording.
     * It only clears that client's preview demand.
     */
    fun onControllerDisconnected(clientId: String): PreviewDemand = synchronized(lock) {
        clientPreviewRequests.remove(clientId)
        recomputePreviewDemandLocked()
    }

    fun onAllControllersDisconnected(): PreviewDemand = synchronized(lock) {
        clientPreviewRequests.clear()
        recomputePreviewDemandLocked()
    }

    private fun recomputePreviewDemandLocked(): PreviewDemand {
        if (clientPreviewRequests.isEmpty() || telemetry.thermalState == PhoneThermalState.CRITICAL) {
            isPreviewStreaming = false
            previewHardwareBlocked = requireHardwarePreviewConfirmation
            return PreviewDemand(enabled = false)
        }
        val requestedFps = clientPreviewRequests.values.maxOf { it.maxFPS }
        val effectiveFps = if (telemetry.thermalState == PhoneThermalState.SERIOUS) {
            minOf(requestedFps, 2)
        } else {
            requestedFps
        }
        val maxWidth = clientPreviewRequests.values.maxOf { it.maxWidth }
        val maxQuality = clientPreviewRequests.values.maxOf { it.jpegQuality }
        if (!requireHardwarePreviewConfirmation) {
            isPreviewStreaming = !previewHardwareBlocked
        }
        return PreviewDemand(
            enabled = true,
            maxFPS = effectiveFps,
            maxWidth = maxWidth,
            jpegQuality = maxQuality,
        )
    }
}
