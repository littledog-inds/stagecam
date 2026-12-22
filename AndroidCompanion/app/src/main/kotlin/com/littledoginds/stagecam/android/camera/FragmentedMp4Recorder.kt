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
import com.littledoginds.stagecam.android.protocol.PresetResolution
import com.littledoginds.stagecam.android.protocol.StageCamJson
import kotlinx.serialization.Serializable
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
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
)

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
class FragmentedMp4Recorder(
    private val outputRootDir: File,
    fragmentIntervalSeconds: Double = 2.0,
    private val onAudioLevelDb: (Double?) -> Unit = {},
) {
    private val rollPolicy = SegmentRollPolicy(fragmentIntervalSeconds)
    private val isRecording = AtomicBoolean(false)
    private val muxerLock = Any()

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

    fun start(
        takeID: String,
        resolution: PresetResolution,
        frameRate: Int,
        preferHevc: Boolean = true,
        includeAudio: Boolean = true,
        useRealtimeBootClock: Boolean = true,
        clockOffsetMs: Double? = null,
        clockUncertaintyMs: Double? = null,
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

        rollPolicy.reset()
        currentTakeID = takeID
        activeResolution = resolution
        activeFrameRate = frameRate
        activeClockOffsetMs = clockOffsetMs
        activeClockUncertaintyMs = clockUncertaintyMs
        this.useRealtimeBootClock = useRealtimeBootClock
        createdAtUtc = utcTimestamp()

        val dir = File(outputRootDir, "take_${utcFileSlug()}_${takeID.take(8)}")
        if (!dir.exists()) dir.mkdirs()
        takeDir = dir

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
        stopInternal()
    }

    fun stop(): Result<TakeSegmentManifest?> = runCatching {
        stopInternal()
    }

    private fun stopInternal(): TakeSegmentManifest? {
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

        synchronized(muxerLock) {
            finalizeCurrentMuxerLocked()?.let { rollPolicy.markFinalSegmentClosed(it) }
            currentVideoFormat = null
            currentAudioFormat = null
            expectAudioTrack = false
        }

        onAudioLevelDb(null)
        if (!wasRecording) return null
        return writeManifestAtomic()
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
                            currentVideoFormat = codec.outputFormat
                            ensureMuxerOpenLocked()
                        }
                    }
                    outIndex >= 0 -> {
                        postStopIdleTries = 0
                        val data = codec.getOutputBuffer(outIndex)
                        val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        val isKeyFrame = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0
                        if (data != null && !isConfig && info.size > 0) {
                            synchronized(muxerLock) {
                                if (muxerStarted && rollPolicy.shouldRollBeforeSample(isKeyFrame, info.presentationTimeUs)) {
                                    rollSegmentLocked(info.presentationTimeUs)
                                }
                                ensureMuxerOpenLocked()
                                if (muxerStarted && videoTrackIndex >= 0 && info.presentationTimeUs >= lastVideoPtsUs) {
                                    lastVideoPtsUs = info.presentationTimeUs
                                    data.position(info.offset)
                                    data.limit(info.offset + info.size)
                                    muxer?.writeSampleData(videoTrackIndex, data, info)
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

    private fun rollSegmentLocked(nextStartPtsUs: Long) {
        val finishedName = finalizeCurrentMuxerLocked()
        if (finishedName != null) {
            rollPolicy.markSegmentFinalized(finishedName, nextStartPtsUs)
            writeManifestAtomic()
        } else {
            // Advance anchor and index even on a failed segment close so subsequent keyframes
            // never spin-loop trying to roll on the same timestamp/filename.
            rollPolicy.advanceAfterFailedRoll(nextStartPtsUs)
        }
        ensureMuxerOpenLocked()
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

    private fun writeManifestAtomic(): TakeSegmentManifest? {
        val dir = takeDir ?: return null
        val manifest = TakeSegmentManifest(
            takeID = currentTakeID,
            createdAtUtc = createdAtUtc,
            videoCodec = activeCodecLabel,
            resolution = if (activeResolution == PresetResolution.P4K) "4K" else "1080p",
            frameRate = activeFrameRate,
            fragmentIntervalSeconds = rollPolicy.fragmentIntervalSeconds,
            clockOffsetMs = activeClockOffsetMs,
            clockUncertaintyMs = activeClockUncertaintyMs,
            segments = rollPolicy.finalizedSegments,
        )
        runCatching {
            val tmp = File(dir, "manifest.json.tmp")
            val target = File(dir, "manifest.json")
            tmp.writeText(StageCamJson.encodeToString(TakeSegmentManifest.serializer(), manifest))
            if (!tmp.renameTo(target)) {
                tmp.copyTo(target, overwrite = true)
                tmp.delete()
            }
        }
        return manifest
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

    private fun utcTimestamp(): String =
        SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date())

    private fun utcFileSlug(): String =
        SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date())
}
