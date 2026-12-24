package com.littledoginds.stagecam.android.camera

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.os.SystemClock
import android.view.Surface
import com.littledoginds.stagecam.android.protocol.ClockSyncEstimator
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.StageCamJson
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import kotlinx.serialization.Serializable
import java.io.File
import java.io.FileOutputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.sqrt

@Serializable
data class TakeSegmentManifest(
    val takeID: String,
    val createdAtUtc: String,
    val videoCodec: String,
    val resolution: String,
    val frameRate: Int,
    val fragmentIntervalSeconds: Double,
    val clockOffsetMs: Double? = null,
    val clockUncertaintyMs: Double? = null,
    val segments: List<String>,
    val schemaVersion: Int = CURRENT_SCHEMA_VERSION,
    val stoppedAtUtc: String? = null,
    val containerFormat: String = TakeConsolidationCoordinator.CONTAINER_SEGMENTED,
    val primaryFile: String? = null,
    val consolidatedFile: String? = null,
    val consolidationStatus: String? = null,
    val originalSegmentCount: Int? = null,
    val firstVideoPtsUs: Long? = null,
    val firstFrameUtcMs: Long? = null,
    val firstFrameUtc: String? = null,
    val firstFrameNodeUtcMs: Long? = null,
    val clockSyncStart: ClockSyncObservation? = null,
    val clockSyncStop: ClockSyncObservation? = null,
    val estimatedClockDriftPpm: Double? = null,
    val cameraOptics: CameraOpticsMetadata? = null,
    val audioRoute: AudioRouteMetadata? = null,
    val takeIdentity: TakeIdentityMetadata? = null,
    val cues: List<TakeCueEntry> = emptyList(),
) {
    companion object {
        const val CURRENT_SCHEMA_VERSION: Int = 2
    }
}

internal fun writeManifestFileAtomic(dir: File, manifest: TakeSegmentManifest) {
    val tmp = File(dir, "manifest.json.tmp")
    val target = File(dir, "manifest.json")
    val bytes = StageCamJson.encodeToString(TakeSegmentManifest.serializer(), manifest)
        .toByteArray(Charsets.UTF_8)
    try {
        FileOutputStream(tmp).use { fos ->
            fos.write(bytes)
            fos.flush()
            fos.fd.sync()
        }
    } catch (e: Exception) {
        runCatching { tmp.delete() }
        throw e
    }
    if (!tmp.renameTo(target)) {
        tmp.copyTo(target, overwrite = true)
        tmp.delete()
    }
}

/**
 * Serialized background I/O writer for `manifest.json` snapshots.
 *
 * Callers snapshot immutable [TakeSegmentManifest] instances with a strictly monotonic sequence
 * while holding `muxerLock` and enqueue them here OUTSIDE `muxerLock` so flash writes never stall
 * audio/video muxing. Pending snapshots are coalesced per take directory BEFORE executor submission
 * so memory stays O(1) during prolonged disk stalls, late lower-sequence rolls never overwrite a
 * take's final manifest, and a newer take never skips a previous take's pending final manifest.
 */
internal class AsyncManifestWriter(
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "stagecam-manifest-io").apply { isDaemon = true }
    },
    private val ownsExecutor: Boolean = true,
    private val writeBlock: (File, TakeSegmentManifest) -> Unit = ::writeManifestFileAtomic,
) {
    private class PendingEntry(
        val dir: File,
        val manifest: TakeSegmentManifest,
        val sequence: Long,
        val waiters: MutableList<CompletableFuture<Result<Unit>>> = mutableListOf(),
    )

    private val stateLock = Any()
    private val pendingByTake = LinkedHashMap<String, PendingEntry>()
    private val highestSeqByTake = HashMap<String, Long>()
    private var drainScheduled = false
    private var isShutdown = false

    @Volatile
    var lastError: Throwable? = null
        private set

    val pendingTakeCount: Int
        get() = synchronized(stateLock) { pendingByTake.size }

    fun enqueue(
        takeDir: File,
        manifest: TakeSegmentManifest,
        sequence: Long? = null,
    ): Future<Result<Unit>>? {
        val takeKey = takeDir.absolutePath
        val waiter = CompletableFuture<Result<Unit>>()
        var shouldSchedule = false
        synchronized(stateLock) {
            if (isShutdown) return null
            val currentHighest = highestSeqByTake[takeKey] ?: -1L
            val resolvedSeq = sequence ?: (currentHighest + 1L)
            if (resolvedSeq <= currentHighest) {
                return null
            }
            highestSeqByTake[takeKey] = resolvedSeq
            val prior = pendingByTake[takeKey]
            val mergedWaiters = prior?.waiters ?: mutableListOf()
            mergedWaiters += waiter
            // Coalesce in-place per take directory before executor submission so stalled I/O
            // retains at most one snapshot per take and never skips another take's final write.
            pendingByTake[takeKey] = PendingEntry(
                dir = takeDir,
                manifest = manifest,
                sequence = resolvedSeq,
                waiters = mergedWaiters,
            )
            if (!drainScheduled) {
                drainScheduled = true
                shouldSchedule = true
            }
        }
        if (shouldSchedule) {
            scheduleDrain()
        }
        return waiter
    }

    fun writeAndAwait(
        takeDir: File,
        manifest: TakeSegmentManifest,
        sequence: Long? = null,
        timeoutMs: Long = 1_500L,
    ): Result<Unit> {
        val future = enqueue(takeDir, manifest, sequence)
            ?: return Result.failure(lastError ?: IllegalStateException("Manifest I/O executor unavailable or snapshot superseded."))
        return runCatching {
            future.get(timeoutMs, TimeUnit.MILLISECONDS)
        }.fold(
            onSuccess = { inner ->
                inner.exceptionOrNull()?.let { lastError = it }
                inner
            },
            onFailure = { err ->
                lastError = err
                Result.failure(err)
            },
        )
    }

    private fun scheduleDrain() {
        runCatching {
            executor.execute { drainLoop() }
        }.onFailure { err ->
            lastError = err
            val abandoned = mutableListOf<CompletableFuture<Result<Unit>>>()
            synchronized(stateLock) {
                drainScheduled = false
                for (entry in pendingByTake.values) {
                    abandoned += entry.waiters
                }
                pendingByTake.clear()
            }
            val failure = Result.failure<Unit>(err)
            abandoned.forEach { it.complete(failure) }
        }
    }

    private fun drainLoop() {
        while (true) {
            val next: PendingEntry? = synchronized(stateLock) {
                val iter = pendingByTake.entries.iterator()
                if (!iter.hasNext()) {
                    drainScheduled = false
                    return@synchronized null
                }
                val entry = iter.next().value
                iter.remove()
                entry
            }
            if (next == null) return
            val outcome = runCatching { writeBlock(next.dir, next.manifest) }
            lastError = outcome.exceptionOrNull()
            next.waiters.forEach { it.complete(outcome) }
        }
    }

    fun shutdown() {
        synchronized(stateLock) {
            isShutdown = true
        }
        if (ownsExecutor) {
            runCatching { executor.shutdown() }
        }
    }
}

/**
 * Hardware H.264/HEVC `MediaCodec` + crash-safe rolling segmented `MediaMuxer` writer.
 *
 * Architecture references (Apache-2.0, `docs/reference-repos.md`):
 * - `pedroSG94/RootEncoder` (Camera2 hardware `MediaCodec` surface encoding pipeline)
 * - `MobileRoboticsSkoltech/RecSync-android` (per-take clock offset manifest metadata)
 *
 * Why rolling keyframe-aligned MP4 segments on Android (minSdk 28):
 * Android's `MediaMuxer` writes the MP4 `moov` atom on `stop()`. Rolling to a new segment on
 * every IDR keyframe boundary >= `fragmentIntervalSeconds` (default 2 s) guarantees every
 * finalized segment has a complete `moov` box on disk and survives battery loss or process death.
 */
class FragmentedMp4Recorder internal constructor(
    private val outputRootDir: File,
    fragmentIntervalSeconds: Double = 2.0,
    private val onAudioLevelDb: (Double?) -> Unit = {},
    private val manifestWriter: AsyncManifestWriter = AsyncManifestWriter(),
    private val consolidator: TakeConsolidationCoordinator = TakeConsolidationCoordinator(),
    private val wallClockMs: () -> Long = { System.currentTimeMillis() },
    private val inlineConsolidationTimeoutMs: Long = 1_500L,
) {
    constructor(
        outputRootDir: File,
        fragmentIntervalSeconds: Double = 2.0,
        onAudioLevelDb: (Double?) -> Unit = {},
    ) : this(
        outputRootDir = outputRootDir,
        fragmentIntervalSeconds = fragmentIntervalSeconds,
        onAudioLevelDb = onAudioLevelDb,
        manifestWriter = AsyncManifestWriter(),
        consolidator = TakeConsolidationCoordinator(),
        wallClockMs = { System.currentTimeMillis() },
        inlineConsolidationTimeoutMs = 1_500L,
    )

    private val rollPolicy = SegmentRollPolicy(fragmentIntervalSeconds)
    private val isRecording = AtomicBoolean(false)
    internal val muxerLock = Any()
    private var nextManifestSequence: Long = 0L
    private val consolidationExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "stagecam-mp4-consolidate").apply { isDaemon = true }
    }
    @Volatile
    private var lastConsolidationFuture: Future<ConsolidationOutcome>? = null

    private data class ManifestSnapshot(
        val dir: File,
        val manifest: TakeSegmentManifest,
        val sequence: Long,
    )

    private var videoCodec: MediaCodec? = null
    private var audioCodec: MediaCodec? = null
    private var audioRecord: AudioRecord? = null
    private var muxer: MediaMuxer? = null
    private var muxerStarted = false
    private var expectAudioTrack = false
    private var videoTrackIndex = -1
    private var audioTrackIndex = -1
    private var lastVideoPtsUs = -1L
    private var lastAudioPtsUs = -1L
    private var currentVideoFormat: MediaFormat? = null
    private var currentAudioFormat: MediaFormat? = null

    private var takeDir: File? = null
    private var currentTakeID: String = ""
    private var currentSegmentFile: File? = null
    private var activeVideoMime: String = MediaFormat.MIMETYPE_VIDEO_HEVC
    private var activeResolution: PresetResolution = PresetResolution.P4K
    private var activeFrameRate: Int = 30
    private var activeClockOffsetMs: Double? = null
    private var activeClockUncertaintyMs: Double? = null
    private var activeClockSyncStart: ClockSyncObservation? = null
    private var activeClockSyncStop: ClockSyncObservation? = null
    private var firstVideoPtsUs: Long? = null
    private var firstFrameUtcMs: Long? = null
    private var firstFrameUtc: String? = null
    private var firstFrameNodeUtcMs: Long? = null
    private var activeOptics: CameraOpticsMetadata? = null
    private var activeAudioRoute: AudioRouteMetadata? = null
    private var activeTakeIdentity: TakeIdentityMetadata? = null
    private var activeLtcChannelDesignation: String? = null
    private var activeCues: List<TakeCueEntry> = emptyList()
    private var recordingStartedWallMs: Long = 0L
    private var stoppedAtUtc: String? = null
    private var useRealtimeBootClock: Boolean = true
    private var createdAtUtc: String = ""

    private var videoDrainThread: Thread? = null
    private var audioPumpThread: Thread? = null
    private var audioDrainThread: Thread? = null

    @Volatile
    var inputSurface: Surface? = null
        private set

    val activeCodecLabel: String
        get() = if (activeVideoMime == MediaFormat.MIMETYPE_VIDEO_HEVC) "hevc" else "h264"

    /**
     * Most recent manifest persistence failure (if any), surfaced separately from recording state
     * so callers can report disk/timeout durability warnings without leaving recording stuck active.
     */
    val lastManifestWriteError: Throwable?
        get() = manifestWriter.lastError

    fun start(
        takeID: String,
        resolution: PresetResolution,
        frameRate: Int,
        preferHevc: Boolean = true,
        includeAudio: Boolean = true,
        useRealtimeBootClock: Boolean = true,
        clockOffsetMs: Double? = null,
        clockUncertaintyMs: Double? = null,
        clockSyncStart: ClockSyncObservation? = null,
        cameraOptics: CameraOpticsMetadata? = null,
        takeIdentity: TakeIdentityMetadata? = null,
        ltcChannelDesignation: String? = null,
    ): Result<Surface> = runCatching {
        check(!isRecording.get()) { "Recorder is already active." }

        val width = if (resolution == PresetResolution.P4K) 3840 else 1920
        val height = if (resolution == PresetResolution.P4K) 2160 else 1080
        val bitrate = when {
            resolution == PresetResolution.P4K && frameRate >= 50 -> 55_000_000
            resolution == PresetResolution.P4K -> 38_000_000
            frameRate >= 50 -> 20_000_000
            else -> 14_000_000
        }

        val nowMs = wallClockMs()
        rollPolicy.reset()
        synchronized(muxerLock) {
            currentTakeID = takeID
            activeResolution = resolution
            activeFrameRate = frameRate
            activeClockSyncStart = clockSyncStart ?: if (clockOffsetMs != null && clockUncertaintyMs != null) {
                ClockSyncObservation(
                    source = "lan_ntp",
                    offsetMs = clockOffsetMs,
                    uncertaintyMs = clockUncertaintyMs,
                    observedAtUtcMs = nowMs,
                )
            } else {
                null
            }
            activeClockSyncStop = null
            activeClockOffsetMs = activeClockSyncStart?.offsetMs ?: clockOffsetMs
            activeClockUncertaintyMs = activeClockSyncStart?.uncertaintyMs ?: clockUncertaintyMs
            firstVideoPtsUs = null
            firstFrameUtcMs = null
            firstFrameUtc = null
            firstFrameNodeUtcMs = null
            activeOptics = cameraOptics
            activeAudioRoute = null
            activeTakeIdentity = takeIdentity
            activeLtcChannelDesignation = ltcChannelDesignation
            activeCues = emptyList()
            recordingStartedWallMs = nowMs
            stoppedAtUtc = null
            this.useRealtimeBootClock = useRealtimeBootClock
            createdAtUtc = utcTimestamp(nowMs)
        }

        val dir = File(outputRootDir, "take_${utcFileSlug(nowMs)}_${takeID.take(8)}")
        if (!dir.exists()) dir.mkdirs()
        synchronized(muxerLock) {
            takeDir = dir
        }

        val codec = configureVideoEncoder(
            width = width,
            height = height,
            frameRate = frameRate,
            bitrate = bitrate,
            preferHevc = preferHevc,
        )
        videoCodec = codec
        val surface = codec.createInputSurface()
        inputSurface = surface
        codec.start()

        expectAudioTrack = false
        lastVideoPtsUs = -1L
        lastAudioPtsUs = -1L

        // Mark recording active BEFORE starting pump/drain worker threads so audio/video loops
        // never observe `isRecording == false` on startup and exit early.
        isRecording.set(true)

        if (includeAudio) {
            runCatching {
                startAudioPipeline()
                if (audioCodec != null) {
                    expectAudioTrack = true
                }
            }
        }

        videoDrainThread = Thread({ drainVideoLoop(codec) }, "stagecam-video-drain").apply {
            priority = Thread.MAX_PRIORITY - 1
            start()
        }
        surface
    }.onFailure {
        stopInternal(clockSyncStop = null)
    }

    /**
     * Records an idempotent UUID cue into the active take without ever blocking or stopping recording.
     */
    fun recordCue(payload: TakeCuePayload): Boolean {
        val pending: ManifestSnapshot? = synchronized(muxerLock) {
            if (!isRecording.get()) return false
            val nowMs = wallClockMs()
            val fallbackElapsed = max(0.0, (nowMs - recordingStartedWallMs) / 1000.0)
            val updated = TakeMetadataSanitizer.mergeCueIdempotent(
                existing = activeCues,
                payload = payload,
                fallbackTimestampUtcMs = nowMs,
                fallbackElapsedSeconds = fallbackElapsed,
            )
            if (updated == activeCues) return@synchronized null
            activeCues = updated
            snapshotManifestLocked()
        }
        if (pending != null) {
            runCatching { manifestWriter.enqueue(pending.dir, pending.manifest, pending.sequence) }
        }
        return true
    }

    /**
     * Updates take editorial identity while recording without ever delaying or disrupting capture.
     */
    fun updateTakeIdentity(identity: TakeIdentityMetadata?) {
        if (identity == null) return
        val pending: ManifestSnapshot? = synchronized(muxerLock) {
            activeTakeIdentity = TakeMetadataSanitizer.mergeIdentity(activeTakeIdentity, identity)
            if (isRecording.get()) snapshotManifestLocked() else null
        }
        if (pending != null) {
            runCatching { manifestWriter.enqueue(pending.dir, pending.manifest, pending.sequence) }
        }
    }

    /**
     * Merges live Camera2 exposure/optics telemetry into the active take's manifest metadata
     * without triggering disk I/O on every frame (persisted on segment rolls and Stop).
     */
    fun updateOpticsTelemetry(transform: (CameraOpticsMetadata?) -> CameraOpticsMetadata?) {
        synchronized(muxerLock) {
            activeOptics = runCatching { transform(activeOptics) }.getOrDefault(activeOptics)
        }
    }

    fun recoverIncompleteTakes(): List<ConsolidationOutcome> =
        runCatching { consolidator.recoverAllIncompleteTakes(outputRootDir) }.getOrDefault(emptyList())

    fun awaitConsolidation(timeoutMs: Long = 10_000L): ConsolidationOutcome? {
        val future = lastConsolidationFuture ?: return null
        return runCatching { future.get(timeoutMs, TimeUnit.MILLISECONDS) }.getOrNull()
    }

    fun stop(clockSyncStop: ClockSyncObservation? = null): Result<TakeSegmentManifest?> = runCatching {
        stopInternal(clockSyncStop = clockSyncStop)
    }

    fun release() {
        runCatching { stopInternal(clockSyncStop = null) }
        runCatching { awaitConsolidation(timeoutMs = 2_000L) }
        runCatching { consolidationExecutor.shutdown() }
        manifestWriter.shutdown()
    }

    private fun stopInternal(clockSyncStop: ClockSyncObservation?): TakeSegmentManifest? {
        val wasRecording = isRecording.getAndSet(false)
        runCatching { videoCodec?.signalEndOfInputStream() }

        audioPumpThread?.join(1_500)
        videoDrainThread?.join(3_000)
        audioDrainThread?.join(1_500)
        audioPumpThread = null
        videoDrainThread = null
        audioDrainThread = null

        runCatching { audioRecord?.stop() }
        runCatching { audioRecord?.release() }
        audioRecord = null

        runCatching { audioCodec?.stop() }
        runCatching { audioCodec?.release() }
        audioCodec = null

        runCatching { videoCodec?.stop() }
        runCatching { videoCodec?.release() }
        videoCodec = null

        runCatching { inputSurface?.release() }
        inputSurface = null

        val stopWallMs = wallClockMs()
        val finalSnapshot: ManifestSnapshot? = synchronized(muxerLock) {
            finalizeCurrentMuxerLocked()?.let { rollPolicy.markFinalSegmentClosed(it) }
            if (wasRecording) {
                stoppedAtUtc = utcTimestamp(stopWallMs)
                if (clockSyncStop != null) {
                    activeClockSyncStop = clockSyncStop
                }
            }
            val snap = if (wasRecording) snapshotManifestLocked(isFinal = true) else null
            currentVideoFormat = null
            currentAudioFormat = null
            expectAudioTrack = false
            snap
        }

        onAudioLevelDb(null)
        if (finalSnapshot == null) return null
        // 1. Persist durable segmented manifest BEFORE consolidation so hard termination during
        // consolidation never loses finalized rolling segments.
        manifestWriter.writeAndAwait(
            takeDir = finalSnapshot.dir,
            manifest = finalSnapshot.manifest,
            sequence = finalSnapshot.sequence,
            timeoutMs = 1_500L,
        )

        // 2. Consolidate finalized segments into one playable `.mp4` on the background consolidator,
        // bounding the inline wait so Stop confirmation stays comfortably within the 5 s controller
        // timeout even on multi-hour 4K concerts.
        if (finalSnapshot.manifest.segments.isEmpty()) {
            return finalSnapshot.manifest
        }
        val future = runCatching {
            consolidationExecutor.submit<ConsolidationOutcome> {
                consolidator.consolidate(finalSnapshot.dir, finalSnapshot.manifest)
            }
        }.getOrNull()
        lastConsolidationFuture = future
        val inlineOutcome = if (future != null && inlineConsolidationTimeoutMs > 0L) {
            runCatching { future.get(inlineConsolidationTimeoutMs, TimeUnit.MILLISECONDS) }.getOrNull()
        } else {
            null
        }
        return when (inlineOutcome) {
            is ConsolidationOutcome.Completed -> inlineOutcome.updatedManifest
            is ConsolidationOutcome.KeptSegments -> inlineOutcome.updatedManifest
            null -> finalSnapshot.manifest
        }
    }

    private fun currentCaptureClockUs(): Long =
        if (useRealtimeBootClock) {
            SystemClock.elapsedRealtimeNanos() / 1_000L
        } else {
            System.nanoTime() / 1_000L
        }

    private fun configureVideoEncoder(
        width: Int,
        height: Int,
        frameRate: Int,
        bitrate: Int,
        preferHevc: Boolean,
    ): MediaCodec {
        val candidates = if (preferHevc) {
            listOf(MediaFormat.MIMETYPE_VIDEO_HEVC, MediaFormat.MIMETYPE_VIDEO_AVC)
        } else {
            listOf(MediaFormat.MIMETYPE_VIDEO_AVC)
        }
        var lastError: Exception? = null
        val iFrameSeconds = max(1, rollPolicy.fragmentIntervalSeconds.toInt())

        for (mime in candidates) {
            try {
                val format = MediaFormat.createVideoFormat(mime, width, height).apply {
                    setInteger(
                        MediaFormat.KEY_COLOR_FORMAT,
                        MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface,
                    )
                    setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                    setInteger(MediaFormat.KEY_FRAME_RATE, frameRate)
                    setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, iFrameSeconds)
                }
                val codec = MediaCodec.createEncoderByType(mime)
                codec.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                activeVideoMime = mime
                return codec
            } catch (e: Exception) {
                lastError = e
            }
        }
        throw IllegalStateException("No hardware H.264/HEVC encoder available.", lastError)
    }

    @SuppressLint("MissingPermission")
    private fun startAudioPipeline() {
        val sampleRate = 48_000
        val channelCount = 1
        val channelConfig = AudioFormat.CHANNEL_IN_MONO
        val minBuf = AudioRecord.getMinBufferSize(
            sampleRate,
            channelConfig,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return

        val record = AudioRecord(
            MediaRecorder.AudioSource.CAMCORDER,
            sampleRate,
            channelConfig,
            AudioFormat.ENCODING_PCM_16BIT,
            minBuf * 2,
        )
        if (record.state != AudioRecord.STATE_INITIALIZED) {
            record.release()
            return
        }

        val codec = try {
            val format = MediaFormat.createAudioFormat(
                MediaFormat.MIMETYPE_AUDIO_AAC,
                sampleRate,
                channelCount,
            ).apply {
                setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
                setInteger(MediaFormat.KEY_BIT_RATE, 128_000)
                setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, minBuf * 2)
            }
            MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).also {
                it.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                it.start()
            }
        } catch (e: Exception) {
            record.release()
            throw e
        }

        try {
            record.startRecording()
        } catch (e: Exception) {
            runCatching { codec.stop() }
            runCatching { codec.release() }
            record.release()
            throw e
        }

        audioRecord = record
        audioCodec = codec

        // Best-effort audio input route detection (USB-C interface, wired mic, built-in mic).
        // Metadata inspection must NEVER throw or delay audio capture.
        runCatching {
            val routed = record.routedDevice
            val routeMeta = AudioRouteClassifier.classify(
                deviceType = routed?.type,
                productName = routed?.productName?.toString(),
                sampleRateHz = sampleRate,
                channelCount = channelCount,
                encoding = "aac-lc",
                ltcChannelDesignation = activeLtcChannelDesignation,
            )
            synchronized(muxerLock) {
                activeAudioRoute = routeMeta
            }
        }

        audioPumpThread = Thread({ pumpAudioLoop(record, codec, minBuf) }, "stagecam-audio-pump").apply {
            start()
        }
        audioDrainThread = Thread({ drainAudioLoop(codec) }, "stagecam-audio-drain").apply {
            start()
        }
    }

    private fun pumpAudioLoop(record: AudioRecord, codec: MediaCodec, bufferBytes: Int) {
        try {
            val pcm = ByteArray(bufferBytes)
            while (isRecording.get()) {
                val read = record.read(pcm, 0, pcm.size)
                if (read <= 0) continue

                onAudioLevelDb(computeRmsDbfs(pcm, read))

                val inputIndex = codec.dequeueInputBuffer(10_000)
                if (inputIndex >= 0) {
                    val dst = codec.getInputBuffer(inputIndex) ?: continue
                    dst.clear()
                    val toCopy = minOf(read, dst.remaining())
                    dst.put(pcm, 0, toCopy)
                    val ptsUs = currentCaptureClockUs()
                    codec.queueInputBuffer(inputIndex, 0, toCopy, ptsUs, 0)
                }
            }
            val eosIndex = codec.dequeueInputBuffer(50_000)
            if (eosIndex >= 0) {
                codec.queueInputBuffer(
                    eosIndex,
                    0,
                    0,
                    currentCaptureClockUs(),
                    MediaCodec.BUFFER_FLAG_END_OF_STREAM,
                )
            }
        } catch (_: Exception) {
            // Codec/AudioRecord shutdown races must never crash the process.
        }
    }

    private fun drainVideoLoop(codec: MediaCodec) {
        try {
            val info = MediaCodec.BufferInfo()
            var postStopIdleTries = 0
            while (true) {
                val outIndex = codec.dequeueOutputBuffer(info, 20_000)
                when {
                    outIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        if (!isRecording.get() && ++postStopIdleTries >= 25) break
                    }
                    outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        postStopIdleTries = 0
                        synchronized(muxerLock) {
                            val fmt = codec.outputFormat
                            currentVideoFormat = fmt
                            extractColorMetadataFromFormatLocked(fmt)
                            ensureMuxerOpenLocked()
                        }
                    }
                    outIndex >= 0 -> {
                        postStopIdleTries = 0
                        val data = codec.getOutputBuffer(outIndex)
                        val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        val isKeyFrame = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                        if (data != null && !isConfig && info.size > 0) {
                            var pendingManifest: ManifestSnapshot? = null
                            try {
                                synchronized(muxerLock) {
                                    if (firstVideoPtsUs == null) {
                                        val timing = TakeMetadataSanitizer.estimateFirstFrameTiming(
                                            firstVideoPtsUs = info.presentationTimeUs,
                                            currentCaptureClockUs = currentCaptureClockUs(),
                                            currentWallUtcMs = wallClockMs(),
                                            startClockSync = activeClockSyncStart,
                                        )
                                        firstVideoPtsUs = timing.firstVideoPtsUs
                                        firstFrameNodeUtcMs = timing.firstFrameNodeUtcMs
                                        firstFrameUtcMs = timing.firstFrameUtcMs
                                        firstFrameUtc = timing.firstFrameUtc
                                    }
                                    if (muxerStarted && rollPolicy.shouldRollBeforeSample(isKeyFrame, info.presentationTimeUs)) {
                                        pendingManifest = finalizeAndSnapshotRollLocked(info.presentationTimeUs)
                                    }
                                    ensureMuxerOpenLocked()
                                    if (muxerStarted && videoTrackIndex >= 0 && info.presentationTimeUs >= lastVideoPtsUs) {
                                        lastVideoPtsUs = info.presentationTimeUs
                                        data.position(info.offset)
                                        data.limit(info.offset + info.size)
                                        muxer?.writeSampleData(videoTrackIndex, data, info)
                                    }
                                }
                            } finally {
                                // Always enqueue finalized-segment manifest outside muxerLock even if
                                // opening the next segment or writing the next sample throws.
                                pendingManifest?.let { snap ->
                                    manifestWriter.enqueue(snap.dir, snap.manifest, snap.sequence)
                                }
                            }
                        }
                        codec.releaseOutputBuffer(outIndex, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break
                    }
                }
            }
        } catch (_: Exception) {
            // Shutdown race or transient encoder fault must never terminate the camera node process.
        }
    }

    private fun drainAudioLoop(codec: MediaCodec) {
        try {
            val info = MediaCodec.BufferInfo()
            var postStopIdleTries = 0
            while (true) {
                val outIndex = codec.dequeueOutputBuffer(info, 20_000)
                when {
                    outIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> {
                        if (!isRecording.get() && ++postStopIdleTries >= 25) break
                    }
                    outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        postStopIdleTries = 0
                        synchronized(muxerLock) {
                            currentAudioFormat = codec.outputFormat
                            ensureMuxerOpenLocked()
                        }
                    }
                    outIndex >= 0 -> {
                        postStopIdleTries = 0
                        val data = codec.getOutputBuffer(outIndex)
                        val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        if (data != null && !isConfig && info.size > 0) {
                            synchronized(muxerLock) {
                                if (muxerStarted && audioTrackIndex >= 0 && info.presentationTimeUs >= lastAudioPtsUs) {
                                    lastAudioPtsUs = info.presentationTimeUs
                                    data.position(info.offset)
                                    data.limit(info.offset + info.size)
                                    muxer?.writeSampleData(audioTrackIndex, data, info)
                                }
                            }
                        }
                        codec.releaseOutputBuffer(outIndex, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) break
                    }
                }
            }
        } catch (_: Exception) {
            // Shutdown race must never terminate the process.
        }
    }

    private fun ensureMuxerOpenLocked() {
        if (muxerStarted) return
        val videoFormat = currentVideoFormat ?: return
        if (expectAudioTrack && currentAudioFormat == null) return
        val dir = takeDir ?: return
        val segName = String.format(Locale.US, "seg_%05d.mp4", rollPolicy.currentSegmentIndex)
        val segFile = File(dir, segName)
        val newMuxer = MediaMuxer(segFile.absolutePath, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        videoTrackIndex = newMuxer.addTrack(videoFormat)
        audioTrackIndex = currentAudioFormat?.let { newMuxer.addTrack(it) } ?: -1
        newMuxer.start()
        muxer = newMuxer
        currentSegmentFile = segFile
        muxerStarted = true
    }

    private fun finalizeAndSnapshotRollLocked(nextStartPtsUs: Long): ManifestSnapshot? {
        val finishedName = finalizeCurrentMuxerLocked()
        return if (finishedName != null) {
            rollPolicy.markSegmentFinalized(finishedName, nextStartPtsUs)
            snapshotManifestLocked()
        } else {
            // Advance anchor and index even on a failed segment close so subsequent keyframes
            // never spin-loop trying to roll on the same timestamp/filename.
            rollPolicy.advanceAfterFailedRoll(nextStartPtsUs)
            null
        }
    }

    /**
     * Finalizes the active [MediaMuxer]. Returns the finalized segment filename ONLY when
     * `muxer.stop()` succeeded (guaranteeing a complete `moov` atom); deletes unfinalized partial
     * files so corrupt MP4s never enter `manifest.json`.
     */
    private fun finalizeCurrentMuxerLocked(): String? {
        val active = muxer
        val file = currentSegmentFile
        muxer = null
        currentSegmentFile = null
        videoTrackIndex = -1
        audioTrackIndex = -1
        val wasStarted = muxerStarted
        muxerStarted = false
        if (active == null) return null

        val stopSucceeded = if (wasStarted) {
            runCatching { active.stop() }.isSuccess
        } else {
            false
        }
        runCatching { active.release() }

        return if (stopSucceeded && file != null && file.exists() && file.length() > 0) {
            file.name
        } else {
            runCatching { file?.delete() }
            null
        }
    }

    private fun extractColorMetadataFromFormatLocked(format: MediaFormat) {
        runCatching {
            val std = if (format.containsKey(MediaFormat.KEY_COLOR_STANDARD)) {
                TakeMetadataSanitizer.mapColorStandard(format.getInteger(MediaFormat.KEY_COLOR_STANDARD))
            } else {
                null
            }
            val transfer = if (format.containsKey(MediaFormat.KEY_COLOR_TRANSFER)) {
                TakeMetadataSanitizer.mapColorTransfer(format.getInteger(MediaFormat.KEY_COLOR_TRANSFER))
            } else {
                null
            }
            val range = if (format.containsKey(MediaFormat.KEY_COLOR_RANGE)) {
                TakeMetadataSanitizer.mapColorRange(format.getInteger(MediaFormat.KEY_COLOR_RANGE))
            } else {
                null
            }
            if (std != null || transfer != null || range != null) {
                val base = activeOptics ?: CameraOpticsMetadata()
                activeOptics = base.copy(
                    colorStandard = std ?: base.colorStandard,
                    colorTransfer = transfer ?: base.colorTransfer,
                    colorRange = range ?: base.colorRange,
                )
            }
        }
    }

    private fun snapshotManifestLocked(isFinal: Boolean = false): ManifestSnapshot? {
        val dir = takeDir ?: return null
        val seq = ++nextManifestSequence
        val finalized = rollPolicy.finalizedSegments
        val driftPpm = ClockSyncEstimator.computeDriftPpm(activeClockSyncStart, activeClockSyncStop)
        val manifest = TakeSegmentManifest(
            takeID = currentTakeID,
            createdAtUtc = createdAtUtc,
            videoCodec = activeCodecLabel,
            resolution = if (activeResolution == PresetResolution.P4K) "4K" else "1080p",
            frameRate = activeFrameRate,
            fragmentIntervalSeconds = rollPolicy.fragmentIntervalSeconds,
            clockOffsetMs = activeClockSyncStart?.offsetMs ?: activeClockOffsetMs,
            clockUncertaintyMs = activeClockSyncStart?.uncertaintyMs ?: activeClockUncertaintyMs,
            segments = finalized,
            schemaVersion = TakeSegmentManifest.CURRENT_SCHEMA_VERSION,
            stoppedAtUtc = stoppedAtUtc,
            containerFormat = TakeConsolidationCoordinator.CONTAINER_SEGMENTED,
            primaryFile = null,
            consolidatedFile = null,
            consolidationStatus = if (isFinal) TakeConsolidationCoordinator.STATUS_PENDING else null,
            originalSegmentCount = finalized.size.takeIf { it > 0 },
            firstVideoPtsUs = firstVideoPtsUs,
            firstFrameUtcMs = firstFrameUtcMs,
            firstFrameUtc = firstFrameUtc,
            firstFrameNodeUtcMs = firstFrameNodeUtcMs,
            clockSyncStart = activeClockSyncStart,
            clockSyncStop = activeClockSyncStop,
            estimatedClockDriftPpm = driftPpm,
            cameraOptics = activeOptics,
            audioRoute = activeAudioRoute,
            takeIdentity = activeTakeIdentity,
            cues = activeCues,
        )
        return ManifestSnapshot(dir = dir, manifest = manifest, sequence = seq)
    }

    /**
     * Test seam exercising the recorder's real [muxerLock] snapshot-and-enqueue path off-lock.
     */
    internal fun snapshotAndEnqueueUnderMuxerLockForTest(
        dir: File,
        takeID: String,
        segmentFileName: String,
        nextStartPtsUs: Long,
    ): Future<Result<Unit>>? {
        var pending: ManifestSnapshot? = null
        try {
            synchronized(muxerLock) {
                takeDir = dir
                currentTakeID = takeID
                if (createdAtUtc.isEmpty()) {
                    createdAtUtc = utcTimestamp()
                }
                rollPolicy.markSegmentFinalized(segmentFileName, nextStartPtsUs)
                pending = snapshotManifestLocked()
            }
        } finally {
            // Mirror drainVideoLoop: submit strictly outside muxerLock.
        }
        return pending?.let { snap ->
            manifestWriter.enqueue(snap.dir, snap.manifest, snap.sequence)
        }
    }

    private fun computeRmsDbfs(pcmBytes: ByteArray, length: Int): Double {
        var sumSq = 0.0
        var count = 0
        var i = 0
        while (i + 1 < length) {
            val sample = ((pcmBytes[i + 1].toInt() shl 8) or (pcmBytes[i].toInt() and 0xFF)).toShort()
            val normalized = sample.toDouble() / 32768.0
            sumSq += normalized * normalized
            count += 1
            i += 2
        }
        if (count == 0) return -60.0
        val rms = sqrt(sumSq / count)
        return if (rms <= 1e-6) -60.0 else (20.0 * log10(rms)).coerceIn(-60.0, 0.0)
    }

    private fun utcTimestamp(epochMs: Long = wallClockMs()): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date(epochMs))

    private fun utcFileSlug(epochMs: Long = wallClockMs()): String =
        SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date(epochMs))
}
