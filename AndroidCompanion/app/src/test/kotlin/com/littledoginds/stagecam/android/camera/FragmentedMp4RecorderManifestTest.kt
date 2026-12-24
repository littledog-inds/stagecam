package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.StageCamJson
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class FragmentedMp4RecorderManifestTest {

    private fun sampleManifest(segments: List<String>): TakeSegmentManifest =
        TakeSegmentManifest(
            takeID = "TAKE-MANIFEST-01",
            createdAtUtc = "2026-12-24T02:00:00Z",
            videoCodec = "hevc",
            resolution = "4K",
            frameRate = 30,
            fragmentIntervalSeconds = 2.0,
            clockOffsetMs = 1.5,
            clockUncertaintyMs = 0.4,
            segments = segments,
        )

    @Test
    fun asyncManifestWriterRunsOffCallerThreadAndNeverBlocksRealRecorderMuxerLock() {
        val tempDir = Files.createTempDirectory("stagecam-manifest-async").toFile()
        val callerThreadName = Thread.currentThread().name
        val writerThreadName = AtomicReference<String?>(null)
        val writeEntered = CountDownLatch(1)
        val allowWriteToFinish = CountDownLatch(1)

        val writer = AsyncManifestWriter(
            writeBlock = { dir, manifest ->
                writerThreadName.set(Thread.currentThread().name)
                writeEntered.countDown()
                allowWriteToFinish.await(3, TimeUnit.SECONDS)
                writeManifestFileAtomic(dir, manifest)
            },
        )
        val recorder = FragmentedMp4Recorder(
            outputRootDir = tempDir,
            manifestWriter = writer,
        )

        try {
            val future = recorder.snapshotAndEnqueueUnderMuxerLockForTest(
                dir = tempDir,
                takeID = "TAKE-MANIFEST-01",
                segmentFileName = "seg_00000.mp4",
                nextStartPtsUs = 2_000_000L,
            )
            assertTrue(writeEntered.await(2, TimeUnit.SECONDS))

            // Another thread can immediately acquire the recorder's real muxerLock while disk I/O is blocked.
            val acquiredOnOtherThread = CountDownLatch(1)
            val probe = Thread {
                synchronized(recorder.muxerLock) {
                    acquiredOnOtherThread.countDown()
                }
            }
            probe.start()
            assertTrue(acquiredOnOtherThread.await(2, TimeUnit.SECONDS))
            probe.join(2_000)

            allowWriteToFinish.countDown()
            future!!.get(3, TimeUnit.SECONDS)

            assertNotEquals(callerThreadName, writerThreadName.get())
            assertTrue(writerThreadName.get()!!.startsWith("stagecam-manifest-io"))

            val manifestFile = File(tempDir, "manifest.json")
            val tmpFile = File(tempDir, "manifest.json.tmp")
            assertTrue(manifestFile.exists())
            assertFalse(tmpFile.exists())

            val parsed = StageCamJson.decodeFromString(
                TakeSegmentManifest.serializer(),
                manifestFile.readText(Charsets.UTF_8),
            )
            assertEquals(listOf("seg_00000.mp4"), parsed.segments)
        } finally {
            writer.shutdown()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun sequentialManifestSnapshotsPreserveMonotonicOrderAndAtomicDurability() {
        val tempDir = Files.createTempDirectory("stagecam-manifest-order").toFile()
        val writer = AsyncManifestWriter()

        try {
            writer.enqueue(tempDir, sampleManifest(listOf("seg_00000.mp4")))
            writer.enqueue(tempDir, sampleManifest(listOf("seg_00000.mp4", "seg_00001.mp4")))
            val flushed = writer.writeAndAwait(
                tempDir,
                sampleManifest(listOf("seg_00000.mp4", "seg_00001.mp4", "seg_00002.mp4")),
            )
            assertTrue(flushed.isSuccess)

            val manifestFile = File(tempDir, "manifest.json")
            val tmpFile = File(tempDir, "manifest.json.tmp")
            assertTrue(manifestFile.exists())
            assertFalse(tmpFile.exists())

            val parsed = StageCamJson.decodeFromString(
                TakeSegmentManifest.serializer(),
                manifestFile.readText(Charsets.UTF_8),
            )
            assertEquals("TAKE-MANIFEST-01", parsed.takeID)
            assertEquals(
                listOf("seg_00000.mp4", "seg_00001.mp4", "seg_00002.mp4"),
                parsed.segments,
            )
        } finally {
            writer.shutdown()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun writeAndAwaitDetectsDiskWriteFailureAndTimeout() {
        val tempDir = Files.createTempDirectory("stagecam-manifest-fail").toFile()
        val failingWriter = AsyncManifestWriter(
            writeBlock = { _, _ -> throw IOException("No space left on device") },
        )
        val releaseSlow = CountDownLatch(1)
        val slowWriter = AsyncManifestWriter(
            writeBlock = { _, _ -> releaseSlow.await(3, TimeUnit.SECONDS) },
        )

        try {
            val diskResult = failingWriter.writeAndAwait(tempDir, sampleManifest(listOf("seg_00000.mp4")))
            assertTrue(diskResult.isFailure)
            assertNotNull(failingWriter.lastError)
            assertTrue(failingWriter.lastError is IOException)

            val timeoutResult = slowWriter.writeAndAwait(
                tempDir,
                sampleManifest(listOf("seg_00000.mp4")),
                timeoutMs = 50L,
            )
            assertTrue(timeoutResult.isFailure)
            assertNotNull(slowWriter.lastError)
        } finally {
            releaseSlow.countDown()
            failingWriter.shutdown()
            slowWriter.shutdown()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun lateLowerSequenceSnapshotCannotOverwriteFinalManifest() {
        val tempDir = Files.createTempDirectory("stagecam-manifest-seq").toFile()
        val writer = AsyncManifestWriter()

        try {
            // Final stop snapshot (sequence 2) lands first.
            val finalWrite = writer.writeAndAwait(
                tempDir,
                sampleManifest(listOf("seg_00000.mp4", "seg_00001.mp4")),
                sequence = 2L,
            )
            assertTrue(finalWrite.isSuccess)

            // A late video-drain roll snapshot (sequence 1) arriving afterward MUST be rejected.
            val staleFuture = writer.enqueue(
                tempDir,
                sampleManifest(listOf("seg_00000.mp4")),
                sequence = 1L,
            )
            assertEquals(null, staleFuture)

            val manifestFile = File(tempDir, "manifest.json")
            val parsed = StageCamJson.decodeFromString(
                TakeSegmentManifest.serializer(),
                manifestFile.readText(Charsets.UTF_8),
            )
            assertEquals(listOf("seg_00000.mp4", "seg_00001.mp4"), parsed.segments)
        } finally {
            writer.shutdown()
            tempDir.deleteRecursively()
        }
    }

    @Test
    fun coalescesRollsPerTakeAndPreservesPriorTakeFinalManifestAcrossTakes() {
        val rootDir = Files.createTempDirectory("stagecam-manifest-takes").toFile()
        val take1Dir = File(rootDir, "take_1").apply { mkdirs() }
        val take2Dir = File(rootDir, "take_2").apply { mkdirs() }
        val firstStarted = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)

        val writer = AsyncManifestWriter(
            writeBlock = { dir, manifest ->
                if (dir == take1Dir && manifest.segments.size == 1) {
                    firstStarted.countDown()
                    releaseFirst.await(3, TimeUnit.SECONDS)
                }
                writeManifestFileAtomic(dir, manifest)
            },
        )

        try {
            // Stall on take 1's first roll.
            writer.enqueue(take1Dir, sampleManifest(listOf("seg_00000.mp4")), sequence = 1L)
            assertTrue(firstStarted.await(2, TimeUnit.SECONDS))

            // Enqueue 10 rapid rolls for take 1 -> coalesced to 1 pending entry for take 1.
            for (i in 2..11) {
                val segs = (0 until i).map { idx -> "seg_0000$idx.mp4" }
                writer.enqueue(take1Dir, sampleManifest(segs), sequence = i.toLong())
            }
            assertEquals(1, writer.pendingTakeCount)

            // Take 2 starts with a higher sequence while take 1's final manifest is still pending:
            // BOTH takes stay queued independently (pendingTakeCount == 2), take 1 is NEVER skipped!
            val take2Future = writer.enqueue(
                take2Dir,
                sampleManifest(listOf("seg_00000.mp4")).copy(takeID = "TAKE-MANIFEST-02"),
                sequence = 12L,
            )
            assertEquals(2, writer.pendingTakeCount)

            releaseFirst.countDown()
            assertTrue(take2Future!!.get(3, TimeUnit.SECONDS).isSuccess)

            val parsed1 = StageCamJson.decodeFromString(
                TakeSegmentManifest.serializer(),
                File(take1Dir, "manifest.json").readText(Charsets.UTF_8),
            )
            val parsed2 = StageCamJson.decodeFromString(
                TakeSegmentManifest.serializer(),
                File(take2Dir, "manifest.json").readText(Charsets.UTF_8),
            )
            assertEquals(11, parsed1.segments.size)
            assertEquals("TAKE-MANIFEST-02", parsed2.takeID)
            assertEquals(listOf("seg_00000.mp4"), parsed2.segments)
        } finally {
            releaseFirst.countDown()
            writer.shutdown()
            rootDir.deleteRecursively()
        }
    }
}
