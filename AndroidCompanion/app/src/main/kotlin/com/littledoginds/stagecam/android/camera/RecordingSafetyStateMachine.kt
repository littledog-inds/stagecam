package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.ClockSyncEstimate
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneCameraStatus
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PhoneNodePlatform
import com.littledoginds.stagecam.android.protocol.PhoneThermalState
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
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
    private var isPreviewStreaming: Boolean = false
    private val clientPreviewRequests = LinkedHashMap<String, PreviewDemand>()

    fun updateServerPort(port: Int) = synchronized(lock) {
        if (port > 0) serverPort = port
    }

    fun updateVideoCodec(codecLabel: String) = synchronized(lock) {
        if (codecLabel.isNotBlank()) videoCodec = codecLabel
    }

    fun updateTelemetry(snapshot: TelemetrySnapshot) = synchronized(lock) {
        telemetry = snapshot
        if (snapshot.thermalState == PhoneThermalState.CRITICAL) {
            isPreviewStreaming = false
        }
    }

    fun updateClockSyncEstimate(estimate: ClockSyncEstimate?) = synchronized(lock) {
        clockSyncEstimate = estimate
    }

    fun currentStatus(): PhoneCameraStatus = synchronized(lock) {
        currentStatusLocked()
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
                )
            }
            if (isRecording) {
                return if (requireStopped) {
                    CommandOutcome(
                        accepted = false,
                        errorCode = "already_recording",
                        message = "Camera is already recording.",
                        status = currentStatusLocked(),
                    )
                } else {
                    CommandOutcome(
                        accepted = true,
                        message = "Already recording.",
                        status = currentStatusLocked(),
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
                    CommandOutcome(accepted = true, status = currentStatusLocked())
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "recorder_start_failed",
                        message = error.message ?: "Failed to start local recording.",
                        status = currentStatusLocked(),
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
                )
            }
            if (!isRecording) {
                return CommandOutcome(
                    accepted = true,
                    message = "Already stopped.",
                    status = currentStatusLocked(),
                )
            }
            if (expectedTakeID != null && !expectedTakeID.equals(activeTakeID, ignoreCase = true)) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "take_mismatch",
                    message = "Active take changed; refresh status before stopping.",
                    status = currentStatusLocked(),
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
                    CommandOutcome(accepted = true, status = currentStatusLocked())
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "recorder_stop_failed",
                        message = error.message ?: "Failed to stop local recording.",
                        status = currentStatusLocked(),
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
                )
            }
            if (isTransitionInFlight) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "busy",
                    message = "Another camera transition is in progress.",
                    status = currentStatusLocked(),
                )
            }
            val found = lenses.firstOrNull { it.lens == lens }
                ?: return CommandOutcome(
                    accepted = false,
                    errorCode = "lens_unavailable",
                    message = "Requested lens $lens is not available on this Android camera.",
                    status = currentStatusLocked(),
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
                    CommandOutcome(accepted = true, status = currentStatusLocked())
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "lens_switch_failed",
                        message = error.message ?: "Failed to switch physical lens.",
                        status = currentStatusLocked(),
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
                )
            }
            if (isTransitionInFlight) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "busy",
                    message = "Another camera transition is in progress.",
                    status = currentStatusLocked(),
                )
            }
            if (newFrameRate !in setOf(24, 25, 30, 50, 60)) {
                return CommandOutcome(
                    accepted = false,
                    errorCode = "unsupported_format",
                    message = "Unsupported frame rate: $newFrameRate fps.",
                    status = currentStatusLocked(),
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
                    CommandOutcome(accepted = true, status = currentStatusLocked())
                },
                onFailure = { error ->
                    CommandOutcome(
                        accepted = false,
                        errorCode = "unsupported_format",
                        message = error.message ?: "Failed to apply video format.",
                        status = currentStatusLocked(),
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
            return PreviewDemand(enabled = false)
        }
        val maxFps = clientPreviewRequests.values.maxOf { it.maxFPS }
        val maxWidth = clientPreviewRequests.values.maxOf { it.maxWidth }
        val maxQuality = clientPreviewRequests.values.maxOf { it.jpegQuality }
        isPreviewStreaming = true
        return PreviewDemand(
            enabled = true,
            maxFPS = maxFps,
            maxWidth = maxWidth,
            jpegQuality = maxQuality,
        )
    }
}
