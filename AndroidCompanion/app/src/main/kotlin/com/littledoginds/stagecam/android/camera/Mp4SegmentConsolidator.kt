package com.littledoginds.stagecam.android.camera

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import com.littledoginds.stagecam.android.protocol.StageCamJson
import java.io.File
import java.nio.ByteBuffer
import kotlin.math.max

/**
 * Pure-Kotlin monotonic timestamp stitcher for concatenating rolling MP4 segments (`seg_NNNNN.mp4`)
 * into a single continuous MP4 timeline without re-encoding.
 *
 * Each Android `MediaMuxer` segment normalizes its opening sample near `t = 0`. This stitcher
 * tracks per-segment minimum/maximum sample timestamps and advances `segmentBaseOffsetUs` by the
 * greater of observed sample span + 1 frame duration or container format duration, while enforcing
 * strictly monotonic PTS per track so `MediaMuxer.writeSampleData` never rejects out-of-order PTS.
 */
internal class SegmentTimelineStitcher(
    frameRate: Int = 30,
) {
    val frameDurationUs: Long = max(1L, 1_000_000L / max(1, frameRate))
    var segmentBaseOffsetUs: Long = 0L
        private set

    private var currentSegmentMinPtsUs: Long? = null
    private var currentSegmentMaxPtsUs: Long = 0L
    private var currentSegmentFormatDurationUs: Long = 0L
    private val lastTrackPtsUs = HashMap<Int, Long>()

    fun beginSegment(reportedFormatDurationUs: Long = 0L) {
        currentSegmentMinPtsUs = null
        currentSegmentMaxPtsUs = 0L
        currentSegmentFormatDurationUs = max(0L, reportedFormatDurationUs)
    }

    /**
     * Remaps a raw sample PTS from the active segment into the consolidated output timeline.
     */
    fun mapSamplePtsUs(trackIndex: Int, rawPtsUs: Long): Long {
        val safeRaw = max(0L, rawPtsUs)
        val segMin = currentSegmentMinPtsUs
        val anchor = if (segMin == null) {
            currentSegmentMinPtsUs = safeRaw
            safeRaw
        } else if (safeRaw < segMin) {
            // Audio/video interleaving can deliver a slightly earlier sample right after segment open.
            currentSegmentMinPtsUs = safeRaw
            safeRaw
        } else {
            segMin
        }
        if (safeRaw > currentSegmentMaxPtsUs) {
            currentSegmentMaxPtsUs = safeRaw
        }

        val relativeUs = max(0L, safeRaw - anchor)
        var candidate = segmentBaseOffsetUs + relativeUs
        val previous = lastTrackPtsUs[trackIndex]
        if (previous != null && candidate <= previous) {
            candidate = previous + 1L
        }
        lastTrackPtsUs[trackIndex] = candidate
        return candidate
    }

    /**
     * Advances [segmentBaseOffsetUs] after all samples in the active segment have been written.
     */
    fun finishSegment() {
        val segMin = currentSegmentMinPtsUs
        val observedSpanUs = if (segMin != null && currentSegmentMaxPtsUs >= segMin) {
            (currentSegmentMaxPtsUs - segMin) + frameDurationUs
        } else {
            0L
        }
        val advanceUs = max(observedSpanUs, currentSegmentFormatDurationUs)
        if (advanceUs > 0L) {
            segmentBaseOffsetUs += advanceUs
        }
    }
}

data class RemuxSummary(
    val videoSampleCount: Int,
    val audioSampleCount: Int,
    val totalDurationUs: Long,
)

/**
 * Pluggable zero-reencode MP4 segment remux and verification backend so orchestration, atomic swaps,
 * storage headroom guards, and crash recovery are 100% JVM unit-testable without Android codecs.
 */
internal interface SegmentRemuxBackend {
    fun remuxSegments(
        segmentFiles: List<File>,
        outputTmpFile: File,
        frameRate: Int,
    ): RemuxSummary

    fun verifyPlayableFile(file: File): Boolean
}

/**
 * Production Android API 28+ lossless zero-reencode remux backend built exclusively on platform
 * `android.media.MediaExtractor` and `android.media.MediaMuxer` (zero external dependencies).
 */
internal class AndroidMediaMuxerConsolidatorBackend : SegmentRemuxBackend {
    override fun remuxSegments(
        segmentFiles: List<File>,
        outputTmpFile: File,
        frameRate: Int,
    ): RemuxSummary {
        require(segmentFiles.isNotEmpty()) { "At least one segment file is required for consolidation." }
        if (outputTmpFile.exists()) outputTmpFile.delete()

        val stitcher = SegmentTimelineStitcher(frameRate = frameRate)
        var muxer: MediaMuxer? = null
        var muxerStarted = false
        var outVideoTrack = -1
        var outAudioTrack = -1
        var videoSamples = 0
        var audioSamples = 0
        var bufferCapacity = 1 * 1024 * 1024 // 1 MB initial; grows dynamically up to 16 MB for 4K IDR frames.
        var sampleBuffer = ByteBuffer.allocateDirect(bufferCapacity)
        val bufferInfo = MediaCodec.BufferInfo()

        try {
            for (segFile in segmentFiles) {
                val extractor = MediaExtractor()
                try {
                    extractor.setDataSource(segFile.absolutePath)
                    var inVideoTrack = -1
                    var inAudioTrack = -1
                    var segVideoFormat: MediaFormat? = null
                    var segAudioFormat: MediaFormat? = null
                    var segFormatDurationUs = 0L

                    for (i in 0 until extractor.trackCount) {
                        val fmt = extractor.getTrackFormat(i)
                        val mime = fmt.getString(MediaFormat.KEY_MIME) ?: continue
                        if (mime.startsWith("video/") && inVideoTrack < 0) {
                            inVideoTrack = i
                            segVideoFormat = fmt
                            if (fmt.containsKey(MediaFormat.KEY_DURATION)) {
                                segFormatDurationUs = max(segFormatDurationUs, fmt.getLong(MediaFormat.KEY_DURATION))
                            }
                            if (fmt.containsKey(MediaFormat.KEY_MAX_INPUT_SIZE)) {
                                val maxIn = fmt.getInteger(MediaFormat.KEY_MAX_INPUT_SIZE)
                                if (maxIn > bufferCapacity && maxIn <= 16 * 1024 * 1024) {
                                    bufferCapacity = maxIn
                                    sampleBuffer = ByteBuffer.allocateDirect(bufferCapacity)
                                }
                            }
                        } else if (mime.startsWith("audio/") && inAudioTrack < 0) {
                            inAudioTrack = i
                            segAudioFormat = fmt
                        }
                    }

                    if (inVideoTrack < 0 || segVideoFormat == null) {
                        continue
                    }

                    if (muxer == null) {
                        val created = MediaMuxer(
                            outputTmpFile.absolutePath,
                            MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4,
                        )
                        if (segVideoFormat.containsKey(MediaFormat.KEY_ROTATION)) {
                            runCatching {
                                created.setOrientationHint(segVideoFormat.getInteger(MediaFormat.KEY_ROTATION))
                            }
                        }
                        outVideoTrack = created.addTrack(segVideoFormat)
                        if (segAudioFormat != null) {
                            outAudioTrack = created.addTrack(segAudioFormat)
                        }
                        created.start()
                        muxer = created
                        muxerStarted = true
                    }

                    extractor.selectTrack(inVideoTrack)
                    if (inAudioTrack >= 0 && outAudioTrack >= 0) {
                        extractor.selectTrack(inAudioTrack)
                    }

                    stitcher.beginSegment(reportedFormatDurationUs = segFormatDurationUs)
                    while (true) {
                        val trackIdx = extractor.sampleTrackIndex
                        if (trackIdx < 0) break

                        val targetOutTrack = when (trackIdx) {
                            inVideoTrack -> outVideoTrack
                            inAudioTrack -> outAudioTrack
                            else -> -1
                        }
                        if (targetOutTrack < 0) {
                            extractor.advance()
                            continue
                        }

                        sampleBuffer.clear()
                        var sampleSize = try {
                            extractor.readSampleData(sampleBuffer, 0)
                        } catch (e: IllegalArgumentException) {
                            // Grow buffer on demand for huge 4K IDR frames.
                            if (bufferCapacity < 16 * 1024 * 1024) {
                                bufferCapacity = minOf(16 * 1024 * 1024, bufferCapacity * 2)
                                sampleBuffer = ByteBuffer.allocateDirect(bufferCapacity)
                                extractor.readSampleData(sampleBuffer, 0)
                            } else {
                                throw e
                            }
                        }
                        if (sampleSize < 0) break

                        val rawPtsUs = extractor.sampleTime
                        if (rawPtsUs >= 0L) {
                            val mappedPtsUs = stitcher.mapSamplePtsUs(targetOutTrack, rawPtsUs)
                            val extractorFlags = extractor.sampleFlags
                            var codecFlags = 0
                            if ((extractorFlags and MediaExtractor.SAMPLE_FLAG_SYNC) != 0) {
                                codecFlags = codecFlags or MediaCodec.BUFFER_FLAG_KEY_FRAME
                            }
                            if ((extractorFlags and MediaExtractor.SAMPLE_FLAG_PARTIAL_FRAME) != 0) {
                                codecFlags = codecFlags or MediaCodec.BUFFER_FLAG_PARTIAL_FRAME
                            }
                            bufferInfo.offset = 0
                            bufferInfo.size = sampleSize
                            bufferInfo.presentationTimeUs = mappedPtsUs
                            bufferInfo.flags = codecFlags
                            sampleBuffer.position(0)
                            sampleBuffer.limit(sampleSize)
                            muxer!!.writeSampleData(targetOutTrack, sampleBuffer, bufferInfo)
                            if (targetOutTrack == outVideoTrack) videoSamples++ else audioSamples++
                        }
                        extractor.advance()
                    }
                    stitcher.finishSegment()
                } finally {
                    runCatching { extractor.release() }
                }
            }

            check(muxer != null && muxerStarted && videoSamples > 0) {
                "No readable video samples found across ${segmentFiles.size} segment(s)."
            }
            muxer!!.stop()
            muxer!!.release()
            muxer = null
            return RemuxSummary(
                videoSampleCount = videoSamples,
                audioSampleCount = audioSamples,
                totalDurationUs = stitcher.segmentBaseOffsetUs,
            )
        } catch (e: Exception) {
            if (muxer != null) {
                if (muxerStarted) runCatching { muxer!!.stop() }
                runCatching { muxer!!.release() }
            }
            runCatching { outputTmpFile.delete() }
            throw e
        }
    }

    override fun verifyPlayableFile(file: File): Boolean {
        if (!file.exists() || !file.isFile || file.length() <= 0L) return false
        val extractor = MediaExtractor()
        return try {
            extractor.setDataSource(file.absolutePath)
            var videoTrack = -1
            for (i in 0 until extractor.trackCount) {
                val mime = extractor.getTrackFormat(i).getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("video/")) {
                    videoTrack = i
                    break
                }
            }
            if (videoTrack < 0) return false
            extractor.selectTrack(videoTrack)
            val probe = ByteBuffer.allocate(64 * 1024)
            extractor.sampleTime >= 0L && extractor.readSampleData(probe, 0) > 0
        } catch (_: Exception) {
            false
        } finally {
            runCatching { extractor.release() }
        }
    }
}

sealed class ConsolidationOutcome {
    data class Completed(
        val primaryFileName: String,
        val originalSegmentCount: Int,
        val updatedManifest: TakeSegmentManifest,
    ) : ConsolidationOutcome()

    data class KeptSegments(
        val reason: String,
        val updatedManifest: TakeSegmentManifest,
    ) : ConsolidationOutcome()
}

/**
 * Pure-Kotlin coordinator that consolidates crash-safe rolling MP4 segments into a single playable
 * `.mp4` file per take while guaranteeing:
 * - Zero footage loss if storage is low, remux fails, or the process is killed mid-consolidation.
 * - Single-segment takes use an instant atomic rename (O(1), zero extra storage).
 * - Multi-segment takes remux into `.tmp`, verify readability, atomically rename, fsync the
 *   updated `manifest.json`, and ONLY THEN delete redundant intermediate `seg_*.mp4` files.
 * - Startup crash recovery scans interrupted take directories (even if killed before final
 *   `manifest.json` flush) and cleanly consolidates or retains recoverable segments.
 */
internal class TakeConsolidationCoordinator(
    private val backend: SegmentRemuxBackend = AndroidMediaMuxerConsolidatorBackend(),
    private val freeSpaceProvider: (File) -> Long = { dir -> dir.usableSpace },
    private val writeManifest: (File, TakeSegmentManifest) -> Unit = ::writeManifestFileAtomic,
    private val safetyHeadroomBytes: Long = 32L * 1024L * 1024L,
) {
    companion object {
        const val CONTAINER_CONSOLIDATED: String = "mp4-consolidated"
        const val CONTAINER_SEGMENTED: String = "mp4-segmented"
        const val STATUS_PENDING: String = "pending"
        const val STATUS_COMPLETED: String = "completed"
        const val STATUS_FAILED_KEPT_SEGMENTS: String = "failed_kept_segments"
        const val STATUS_RECOVERED: String = "recovered"
        private val segmentPattern = Regex("^seg_\\d+\\.mp4$")
    }

    fun consolidatedFileName(takeDir: File, takeID: String): String {
        val cleanSlug = takeDir.name
            .replace(Regex("[^A-Za-z0-9._-]"), "_")
            .takeIf { it.isNotBlank() }
            ?: "take_${takeID.take(8)}"
        return "$cleanSlug.mp4"
    }

    fun consolidate(
        takeDir: File,
        manifest: TakeSegmentManifest,
        statusOnSuccess: String = STATUS_COMPLETED,
    ): ConsolidationOutcome {
        // Already consolidated and verified on disk.
        val existingPrimary = (manifest.primaryFile ?: manifest.consolidatedFile)?.takeIf { isSafeRelativeFileName(it) }
        if (!existingPrimary.isNullOrBlank()) {
            val existingFile = File(takeDir, existingPrimary)
            if (backend.verifyPlayableFile(existingFile)) {
                return ConsolidationOutcome.Completed(
                    primaryFileName = existingPrimary,
                    originalSegmentCount = manifest.originalSegmentCount ?: max(1, manifest.segments.size),
                    updatedManifest = manifest,
                )
            }
        }

        val segmentFiles = manifest.segments
            .filter { isSafeRelativeFileName(it) }
            .map { File(takeDir, it) }
            .filter { it.exists() && it.isFile && it.length() > 0L }

        if (segmentFiles.isEmpty()) {
            val failed = manifest.copy(
                containerFormat = CONTAINER_SEGMENTED,
                consolidationStatus = STATUS_FAILED_KEPT_SEGMENTS,
            )
            runCatching { writeManifest(takeDir, failed) }
            return ConsolidationOutcome.KeptSegments("No finalized segment files present.", failed)
        }

        val targetName = consolidatedFileName(takeDir, manifest.takeID)
        val targetFile = File(takeDir, targetName)
        val tmpFile = File(takeDir, "$targetName.tmp")

        // Fast-path: single segment -> atomic rename directly to the consolidated filename (zero extra storage).
        if (segmentFiles.size == 1) {
            val onlySeg = segmentFiles[0]
            if (onlySeg.name == targetName) {
                val updated = manifest.copy(
                    schemaVersion = TakeSegmentManifest.CURRENT_SCHEMA_VERSION,
                    containerFormat = CONTAINER_CONSOLIDATED,
                    primaryFile = targetName,
                    consolidatedFile = targetName,
                    consolidationStatus = statusOnSuccess,
                    originalSegmentCount = manifest.originalSegmentCount ?: 1,
                    segments = listOf(targetName),
                )
                writeManifest(takeDir, updated)
                return ConsolidationOutcome.Completed(targetName, 1, updated)
            }
            if (!backend.verifyPlayableFile(onlySeg)) {
                val failed = manifest.copy(
                    containerFormat = CONTAINER_SEGMENTED,
                    consolidationStatus = STATUS_FAILED_KEPT_SEGMENTS,
                )
                runCatching { writeManifest(takeDir, failed) }
                return ConsolidationOutcome.KeptSegments("Single segment failed verification.", failed)
            }
            val renamed = if (onlySeg.renameTo(targetFile)) {
                true
            } else {
                runCatching {
                    onlySeg.copyTo(targetFile, overwrite = true)
                    backend.verifyPlayableFile(targetFile)
                }.getOrDefault(false)
            }
            if (!renamed || !backend.verifyPlayableFile(targetFile)) {
                runCatching { targetFile.delete() }
                val failed = manifest.copy(
                    containerFormat = CONTAINER_SEGMENTED,
                    consolidationStatus = STATUS_FAILED_KEPT_SEGMENTS,
                )
                runCatching { writeManifest(takeDir, failed) }
                return ConsolidationOutcome.KeptSegments("Single-segment atomic promote failed.", failed)
            }
            val updated = manifest.copy(
                schemaVersion = TakeSegmentManifest.CURRENT_SCHEMA_VERSION,
                containerFormat = CONTAINER_CONSOLIDATED,
                primaryFile = targetName,
                consolidatedFile = targetName,
                consolidationStatus = statusOnSuccess,
                originalSegmentCount = 1,
                segments = listOf(targetName),
            )
            writeManifest(takeDir, updated)
            if (onlySeg.exists() && onlySeg.absolutePath != targetFile.absolutePath) {
                runCatching { onlySeg.delete() }
            }
            return ConsolidationOutcome.Completed(targetName, 1, updated)
        }

        // Multi-segment consolidation: verify sufficient free storage BEFORE copying so we never fill the disk.
        val totalBytes = segmentFiles.sumOf { it.length() }
        val usableBytes = runCatching { freeSpaceProvider(takeDir) }.getOrDefault(0L)
        if (usableBytes < totalBytes + safetyHeadroomBytes) {
            val kept = manifest.copy(
                containerFormat = CONTAINER_SEGMENTED,
                consolidationStatus = STATUS_FAILED_KEPT_SEGMENTS,
                originalSegmentCount = segmentFiles.size,
            )
            runCatching { writeManifest(takeDir, kept) }
            return ConsolidationOutcome.KeptSegments(
                "Insufficient free storage for consolidation (need ${totalBytes + safetyHeadroomBytes} B, have $usableBytes B); keeping crash-safe segments.",
                kept,
            )
        }

        return try {
            backend.remuxSegments(
                segmentFiles = segmentFiles,
                outputTmpFile = tmpFile,
                frameRate = manifest.frameRate,
            )
            if (!backend.verifyPlayableFile(tmpFile)) {
                runCatching { tmpFile.delete() }
                val kept = manifest.copy(
                    containerFormat = CONTAINER_SEGMENTED,
                    consolidationStatus = STATUS_FAILED_KEPT_SEGMENTS,
                    originalSegmentCount = segmentFiles.size,
                )
                runCatching { writeManifest(takeDir, kept) }
                return ConsolidationOutcome.KeptSegments("Consolidated MP4 failed post-remux verification.", kept)
            }

            if (targetFile.exists()) targetFile.delete()
            if (!tmpFile.renameTo(targetFile)) {
                tmpFile.copyTo(targetFile, overwrite = true)
                tmpFile.delete()
            }
            check(backend.verifyPlayableFile(targetFile)) {
                "Consolidated MP4 failed final verification after rename."
            }

            // Persist updated manifest BEFORE removing intermediate segments so a crash at any
            // step never leaves an orphaned state.
            val updated = manifest.copy(
                schemaVersion = TakeSegmentManifest.CURRENT_SCHEMA_VERSION,
                containerFormat = CONTAINER_CONSOLIDATED,
                primaryFile = targetName,
                consolidatedFile = targetName,
                consolidationStatus = statusOnSuccess,
                originalSegmentCount = segmentFiles.size,
                segments = listOf(targetName),
            )
            writeManifest(takeDir, updated)

            for (seg in segmentFiles) {
                if (seg.absolutePath != targetFile.absolutePath) {
                    runCatching { seg.delete() }
                }
            }
            ConsolidationOutcome.Completed(targetName, segmentFiles.size, updated)
        } catch (e: Exception) {
            runCatching { tmpFile.delete() }
            val kept = manifest.copy(
                containerFormat = CONTAINER_SEGMENTED,
                consolidationStatus = STATUS_FAILED_KEPT_SEGMENTS,
                originalSegmentCount = segmentFiles.size,
            )
            runCatching { writeManifest(takeDir, kept) }
            ConsolidationOutcome.KeptSegments(e.message ?: "Consolidation failed; kept segments.", kept)
        }
    }

    /**
     * Startup crash recovery for an interrupted take directory:
     * - Removes any leftover `.tmp` files from an interrupted consolidation or manifest write.
     * - Loads `manifest.json` if present, or synthesizes a recovery manifest from valid `seg_NNNNN.mp4`
     *   files on disk if the process was hard-killed before the first manifest flush.
     * - Consolidates recoverable segments into one playable `.mp4` while preserving all valid segments
     *   if consolidation cannot proceed.
     */
    fun recoverTakeDirectory(takeDir: File): ConsolidationOutcome? {
        if (!takeDir.exists() || !takeDir.isDirectory) return null

        // Clean up any partial .tmp artifacts from a hard kill.
        takeDir.listFiles()
            ?.filter { it.isFile && it.name.endsWith(".tmp") }
            ?.forEach { runCatching { it.delete() } }

        val manifestFile = File(takeDir, "manifest.json")
        val parsedManifest: TakeSegmentManifest? = if (manifestFile.exists() && manifestFile.length() > 0L) {
            runCatching {
                StageCamJson.decodeFromString(
                    TakeSegmentManifest.serializer(),
                    manifestFile.readText(Charsets.UTF_8),
                )
            }.getOrNull()
        } else {
            null
        }

        // If already consolidated & verified, nothing to do.
        if (parsedManifest != null) {
            val existingPrimary = (parsedManifest.primaryFile ?: parsedManifest.consolidatedFile)
                ?.takeIf { isSafeRelativeFileName(it) }
            if (!existingPrimary.isNullOrBlank() && backend.verifyPlayableFile(File(takeDir, existingPrimary))) {
                return ConsolidationOutcome.Completed(
                    primaryFileName = existingPrimary,
                    originalSegmentCount = parsedManifest.originalSegmentCount ?: 1,
                    updatedManifest = parsedManifest,
                )
            }
        }

        // Discover valid finalized segment files on disk (preferring manifest order plus any newer valid segments).
        val diskSegments = takeDir.listFiles()
            ?.filter { it.isFile && segmentPattern.matches(it.name) && it.length() > 0L }
            ?.sortedBy { it.name }
            ?.filter { backend.verifyPlayableFile(it) }
            .orEmpty()

        val manifestValidSegments = parsedManifest?.segments
            ?.filter { isSafeRelativeFileName(it) }
            ?.map { File(takeDir, it) }
            ?.filter { it.exists() && it.isFile && it.length() > 0L && backend.verifyPlayableFile(it) }
            .orEmpty()

        val combinedNames = LinkedHashSet<String>()
        manifestValidSegments.forEach { combinedNames += it.name }
        diskSegments.forEach { combinedNames += it.name }

        if (combinedNames.isEmpty()) return null

        val recoveryManifest = (parsedManifest ?: TakeSegmentManifest(
            takeID = takeDir.name.removePrefix("take_").takeLast(8).ifBlank { "RECOVERED" },
            createdAtUtc = TakeMetadataSanitizer.formatIso8601UtcMillis(takeDir.lastModified()),
            videoCodec = "hevc",
            resolution = "4K",
            frameRate = 30,
            fragmentIntervalSeconds = 2.0,
            segments = combinedNames.toList(),
        )).copy(
            segments = combinedNames.toList(),
            originalSegmentCount = combinedNames.size,
        )

        return consolidate(
            takeDir = takeDir,
            manifest = recoveryManifest,
            statusOnSuccess = STATUS_RECOVERED,
        )
    }

    private fun isSafeRelativeFileName(name: String): Boolean {
        val trimmed = name.trim()
        if (trimmed.isEmpty()) return false
        if (trimmed.startsWith(".") || trimmed.contains("..")) return false
        if (trimmed.contains("/") || trimmed.contains("\\")) return false
        return true
    }

    /**
     * Scans all take subdirectories under [outputRootDir] and recovers any unconsolidated takes.
     */
    fun recoverAllIncompleteTakes(outputRootDir: File): List<ConsolidationOutcome> {
        if (!outputRootDir.exists() || !outputRootDir.isDirectory) return emptyList()
        val takeDirs = outputRootDir.listFiles()
            ?.filter { it.isDirectory && it.name.startsWith("take_") }
            ?.sortedBy { it.name }
            .orEmpty()
        return takeDirs.mapNotNull { dir ->
            runCatching { recoverTakeDirectory(dir) }.getOrNull()
        }
    }
}
