package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.ClockSyncEstimator
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.StageCamJson
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import com.littledoginds.stagecam.android.protocol.TakeIdentityPayload
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class Mp4ConsolidationAndMetadataTest {

    private class FakeRemuxBackend(
        private val shouldFailRemux: Boolean = false,
        private val failVerifyOnNames: Set<String> = emptySet(),
    ) : SegmentRemuxBackend {
        var remuxInvocationCount = 0
        var lastRemuxedSegments: List<String> = emptyList()

        override fun remuxSegments(
            segmentFiles: List<File>,
            outputTmpFile: File,
            frameRate: Int,
        ): RemuxSummary {
            remuxInvocationCount += 1
            lastRemuxedSegments = segmentFiles.map { it.name }
            if (shouldFailRemux) {
                throw IllegalStateException("Simulated muxer I/O failure")
            }
            val combined = ByteArray(segmentFiles.sumOf { it.length().toInt() })
            var cursor = 0
            for (seg in segmentFiles) {
                val bytes = seg.readBytes()
                System.arraycopy(bytes, 0, combined, cursor, bytes.size)
                cursor += bytes.size
            }
            outputTmpFile.writeBytes(combined)
            return RemuxSummary(
                videoSampleCount = segmentFiles.size * 60,
                audioSampleCount = segmentFiles.size * 94,
                totalDurationUs = segmentFiles.size * 2_000_000L,
            )
        }

        override fun verifyPlayableFile(file: File): Boolean {
            if (!file.exists() || !file.isFile || file.length() <= 0L) return false
            if (file.name in failVerifyOnNames) return false
            val header = file.readBytes()
            return header.size >= 4 && header[0] == 'M'.code.toByte() && header[1] == 'P'.code.toByte()
        }
    }

    private fun writeFakeValidMp4(file: File, payload: String) {
        file.writeBytes("MP4:$payload".toByteArray(Charsets.UTF_8))
    }

    private fun sampleEnrichedManifest(
        takeID: String = "TAKE-CONSOLIDATE-01",
        segments: List<String>,
    ): TakeSegmentManifest = TakeSegmentManifest(
        takeID = takeID,
        createdAtUtc = "2026-12-24T02:00:00Z",
        stoppedAtUtc = "2026-12-24T02:00:06Z",
        videoCodec = "hevc",
        resolution = "4K",
        frameRate = 30,
        fragmentIntervalSeconds = 2.0,
        clockOffsetMs = 18.5,
        clockUncertaintyMs = 1.5,
        segments = segments,
        firstVideoPtsUs = 12_345_000L,
        firstFrameUtcMs = 1_798_077_600_120L,
        firstFrameUtc = "2026-12-24T02:00:00.120Z",
        firstFrameNodeUtcMs = 1_798_077_600_139L,
        clockSyncStart = ClockSyncObservation(
            source = "lan_ntp",
            offsetMs = 18.5,
            uncertaintyMs = 1.5,
            observedAtUtcMs = 1_798_077_600_000L,
            roundTripMs = 3L,
            sampleCount = 6,
        ),
        clockSyncStop = ClockSyncObservation(
            source = "lan_ntp",
            offsetMs = 18.8,
            uncertaintyMs = 2.0,
            observedAtUtcMs = 1_798_077_660_000L,
            roundTripMs = 4L,
            sampleCount = 8,
        ),
        estimatedClockDriftPpm = 5.0,
        cameraOptics = CameraOpticsMetadata(
            lensBucket = "telephoto",
            lensDisplayLabel = "3x",
            focalLengthMm = 7.9,
            focalLengthEquivalent35mm = 67,
            sensorPhysicalWidthMm = 4.2,
            sensorPhysicalHeightMm = 3.1,
            apertureFNumber = 2.4,
            isoSensitivity = 400,
            exposureTimeNs = 16_666_666L,
            colorStandard = "BT709",
            colorTransfer = "SDR_VIDEO",
            colorRange = "LIMITED",
            whiteBalanceMode = "AUTO",
            stabilizationMode = "OPTICAL",
            timestampSource = "REALTIME",
        ),
        audioRoute = AudioRouteMetadata(
            routeCategory = "usb_audio_interface",
            deviceLabel = "Focusrite Scarlett 2i2",
            isUsbAudioInterface = true,
            ltcChannelDesignation = "left",
            sampleRateHz = 48_000,
            channelCount = 1,
            encoding = "aac-lc",
        ),
        takeIdentity = TakeIdentityMetadata(
            showID = "11111111-2222-4333-8444-555555555555",
            showTitle = "Winter Recital",
            takeNumber = 3,
            scene = "Act 1",
            cameraAlias = "CAM-B",
            cameraRole = "Stage Left",
            deviceLabel = "Galaxy S25 Ultra",
        ),
        cues = listOf(
            TakeCueEntry(
                id = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
                label = "Song 1 - Overture",
                cueType = "segment",
                timestampUtcMs = 1_798_077_601_000L,
                elapsedSeconds = 1.0,
            ),
        ),
    )

    @Test
    fun multiSegmentTakeConsolidatesAtomicallyIntoSinglePlayableFileAndCleansSegments() {
        val rootDir = Files.createTempDirectory("stagecam-consolidate-multi").toFile()
        val takeDir = File(rootDir, "take_20261224_020000_TAKECONS").apply { mkdirs() }
        val backend = FakeRemuxBackend()
        val coordinator = TakeConsolidationCoordinator(
            backend = backend,
            freeSpaceProvider = { 10L * 1024L * 1024L * 1024L },
        )

        try {
            val segNames = listOf("seg_00000.mp4", "seg_00001.mp4", "seg_00002.mp4")
            segNames.forEachIndexed { idx, name -> writeFakeValidMp4(File(takeDir, name), "chunk-$idx;") }
            val manifest = sampleEnrichedManifest(segments = segNames)

            val outcome = coordinator.consolidate(takeDir, manifest)
            assertTrue(outcome is ConsolidationOutcome.Completed)
            val completed = outcome as ConsolidationOutcome.Completed
            assertEquals("take_20261224_020000_TAKECONS.mp4", completed.primaryFileName)
            assertEquals(3, completed.originalSegmentCount)
            assertEquals(1, backend.remuxInvocationCount)
            assertEquals(segNames, backend.lastRemuxedSegments)

            val consolidatedFile = File(takeDir, completed.primaryFileName)
            assertTrue(consolidatedFile.exists())
            assertEquals(
                "MP4:chunk-0;MP4:chunk-1;MP4:chunk-2;",
                consolidatedFile.readText(Charsets.UTF_8),
            )
            // Redundant intermediate segments removed ONLY after verification and manifest fsync.
            for (name in segNames) {
                assertFalse("Segment $name should be cleaned up", File(takeDir, name).exists())
            }
            assertFalse(File(takeDir, "${completed.primaryFileName}.tmp").exists())

            val persisted = StageCamJson.decodeFromString(
                TakeSegmentManifest.serializer(),
                File(takeDir, "manifest.json").readText(Charsets.UTF_8),
            )
            assertEquals(TakeSegmentManifest.CURRENT_SCHEMA_VERSION, persisted.schemaVersion)
            assertEquals(TakeConsolidationCoordinator.CONTAINER_CONSOLIDATED, persisted.containerFormat)
            assertEquals(completed.primaryFileName, persisted.primaryFile)
            assertEquals(completed.primaryFileName, persisted.consolidatedFile)
            assertEquals(TakeConsolidationCoordinator.STATUS_COMPLETED, persisted.consolidationStatus)
            assertEquals(3, persisted.originalSegmentCount)
            assertEquals(listOf(completed.primaryFileName), persisted.segments)
            assertEquals(12_345_000L, persisted.firstVideoPtsUs)
            assertEquals("lan_ntp", persisted.clockSyncStart?.source)
            assertEquals("lan_ntp", persisted.clockSyncStop?.source)
            assertEquals(67, persisted.cameraOptics?.focalLengthEquivalent35mm)
            assertEquals("usb_audio_interface", persisted.audioRoute?.routeCategory)
            assertEquals("left", persisted.audioRoute?.ltcChannelDesignation)
            assertEquals("Winter Recital", persisted.takeIdentity?.showTitle)
            assertEquals(1, persisted.cues.size)
        } finally {
            rootDir.deleteRecursively()
        }
    }

    @Test
    fun singleSegmentFastPathPromotesAtomicallyWithoutRemuxing() {
        val rootDir = Files.createTempDirectory("stagecam-consolidate-single").toFile()
        val takeDir = File(rootDir, "take_20261224_020500_SHORT001").apply { mkdirs() }
        val backend = FakeRemuxBackend()
        val coordinator = TakeConsolidationCoordinator(
            backend = backend,
            freeSpaceProvider = { 0L }, // Even with zero extra free space, single-segment rename succeeds!
        )

        try {
            writeFakeValidMp4(File(takeDir, "seg_00000.mp4"), "only-segment")
            val outcome = coordinator.consolidate(takeDir, sampleEnrichedManifest(segments = listOf("seg_00000.mp4")))
            assertTrue(outcome is ConsolidationOutcome.Completed)
            val completed = outcome as ConsolidationOutcome.Completed
            assertEquals(0, backend.remuxInvocationCount)
            assertTrue(File(takeDir, completed.primaryFileName).exists())
            assertFalse(File(takeDir, "seg_00000.mp4").exists())
            assertEquals(completed.primaryFileName, completed.updatedManifest.primaryFile)
        } finally {
            rootDir.deleteRecursively()
        }
    }

    @Test
    fun insufficientStorageOrRemuxFailureKeepsAllCrashSafeSegmentsIntact() {
        val rootDir = Files.createTempDirectory("stagecam-consolidate-fallback").toFile()
        val takeDir = File(rootDir, "take_20261224_021000_LOWSPACE").apply { mkdirs() }
        val segNames = listOf("seg_00000.mp4", "seg_00001.mp4")

        try {
            segNames.forEachIndexed { idx, name -> writeFakeValidMp4(File(takeDir, name), "seg-$idx") }

            // 1. Low storage skips remux and keeps segments untouched.
            val lowSpaceCoord = TakeConsolidationCoordinator(
                backend = FakeRemuxBackend(),
                freeSpaceProvider = { 1024L },
                safetyHeadroomBytes = 32L * 1024L * 1024L,
            )
            val lowOutcome = lowSpaceCoord.consolidate(takeDir, sampleEnrichedManifest(segments = segNames))
            assertTrue(lowOutcome is ConsolidationOutcome.KeptSegments)
            for (name in segNames) {
                assertTrue(File(takeDir, name).exists())
            }
            val lowManifest = (lowOutcome as ConsolidationOutcome.KeptSegments).updatedManifest
            assertNull(lowManifest.primaryFile)
            assertEquals(TakeConsolidationCoordinator.STATUS_FAILED_KEPT_SEGMENTS, lowManifest.consolidationStatus)
            assertEquals(segNames, lowManifest.segments)

            // 2. Remux failure deletes .tmp and preserves all segments.
            val failCoord = TakeConsolidationCoordinator(
                backend = FakeRemuxBackend(shouldFailRemux = true),
                freeSpaceProvider = { 10L * 1024L * 1024L * 1024L },
            )
            val failOutcome = failCoord.consolidate(takeDir, sampleEnrichedManifest(segments = segNames))
            assertTrue(failOutcome is ConsolidationOutcome.KeptSegments)
            for (name in segNames) {
                assertTrue(File(takeDir, name).exists())
            }
            assertFalse(File(takeDir, "take_20261224_021000_LOWSPACE.mp4.tmp").exists())
        } finally {
            rootDir.deleteRecursively()
        }
    }

    @Test
    fun crashRecoveryReclaimsOrphanedSegmentsAfterHardProcessKill() {
        val rootDir = Files.createTempDirectory("stagecam-crash-recovery").toFile()
        val takeDir = File(rootDir, "take_20261224_021500_KILLED01").apply { mkdirs() }
        val backend = FakeRemuxBackend()
        val coordinator = TakeConsolidationCoordinator(
            backend = backend,
            freeSpaceProvider = { 10L * 1024L * 1024L * 1024L },
        )

        try {
            // Simulate hard SIGKILL mid-take: 2 valid finalized segments, 1 corrupt partial segment
            // (unfinalized moov), 1 leftover .tmp file, and NO manifest.json flushed yet!
            writeFakeValidMp4(File(takeDir, "seg_00000.mp4"), "good-0;")
            writeFakeValidMp4(File(takeDir, "seg_00001.mp4"), "good-1;")
            File(takeDir, "seg_00002.mp4").writeBytes("CORRUPT_NO_MOOV".toByteArray())
            File(takeDir, "manifest.json.tmp").writeText("{truncated")

            val recovered = coordinator.recoverAllIncompleteTakes(rootDir)
            assertEquals(1, recovered.size)
            assertTrue(recovered[0] is ConsolidationOutcome.Completed)
            val completed = recovered[0] as ConsolidationOutcome.Completed
            assertEquals(2, completed.originalSegmentCount)
            assertEquals(TakeConsolidationCoordinator.STATUS_RECOVERED, completed.updatedManifest.consolidationStatus)
            assertEquals("MP4:good-0;MP4:good-1;", File(takeDir, completed.primaryFileName).readText(Charsets.UTF_8))
            assertFalse(File(takeDir, "manifest.json.tmp").exists())
            assertFalse(File(takeDir, "seg_00000.mp4").exists())
            assertFalse(File(takeDir, "seg_00001.mp4").exists())
        } finally {
            rootDir.deleteRecursively()
        }
    }

    @Test
    fun segmentTimelineStitcherEnforcesMonotonicPtsAcrossZeroBasedSegments() {
        val stitcher = SegmentTimelineStitcher(frameRate = 30)

        // Segment 0: 0..1_966_666 us (60 frames @ 30fps).
        stitcher.beginSegment(reportedFormatDurationUs = 2_000_000L)
        assertEquals(0L, stitcher.mapSamplePtsUs(0, 0L))
        assertEquals(33_333L, stitcher.mapSamplePtsUs(0, 33_333L))
        // Duplicate timestamp on same track is nudged monotonically by +1 us instead of throwing.
        assertEquals(33_334L, stitcher.mapSamplePtsUs(0, 33_333L))
        assertEquals(1_966_666L, stitcher.mapSamplePtsUs(0, 1_966_666L))
        stitcher.finishSegment()
        assertEquals(2_000_000L, stitcher.segmentBaseOffsetUs)

        // Segment 1 resets to 0 in MediaExtractor -> mapped cleanly to >= 2_000_000 us.
        stitcher.beginSegment(reportedFormatDurationUs = 2_000_000L)
        assertEquals(2_000_000L, stitcher.mapSamplePtsUs(0, 0L))
        assertEquals(2_033_333L, stitcher.mapSamplePtsUs(0, 33_333L))
        // Audio track (index 1) maps independently without colliding with video track PTS.
        assertEquals(2_000_000L, stitcher.mapSamplePtsUs(1, 0L))
        stitcher.finishSegment()
        assertEquals(4_000_000L, stitcher.segmentBaseOffsetUs)
    }

    @Test
    fun decodesLegacyV1SegmentedManifestWithoutNewFields() {
        val legacyJson = """
        {
          "takeID": "LEGACY-TAKE-001",
          "createdAtUtc": "2026-10-01T19:30:00Z",
          "videoCodec": "h264",
          "resolution": "1080p",
          "frameRate": 30,
          "fragmentIntervalSeconds": 2.0,
          "clockOffsetMs": -12.5,
          "clockUncertaintyMs": 3.0,
          "segments": ["seg_00000.mp4", "seg_00001.mp4", "seg_00002.mp4"]
        }
        """.trimIndent()

        val decoded = StageCamJson.decodeFromString(TakeSegmentManifest.serializer(), legacyJson)
        assertEquals("LEGACY-TAKE-001", decoded.takeID)
        assertEquals(listOf("seg_00000.mp4", "seg_00001.mp4", "seg_00002.mp4"), decoded.segments)
        assertNull(decoded.primaryFile)
        assertNull(decoded.consolidatedFile)
        assertNull(decoded.clockSyncStart)
        assertNull(decoded.cameraOptics)
        assertTrue(decoded.cues.isEmpty())
    }

    @Test
    fun timingAudioRoutePrivacySanitizationAndIdempotentCueMerging() {
        // First-frame timing accounts for encoder pipeline lag and node clock offset (node = controller + offset).
        val timing = TakeMetadataSanitizer.estimateFirstFrameTiming(
            firstVideoPtsUs = 10_000_000L,
            currentCaptureClockUs = 10_040_000L, // 40 ms encoder lag
            currentWallUtcMs = 1_798_077_600_100L,
            startClockSync = ClockSyncObservation(
                source = "lan_ntp",
                offsetMs = 20.0,
                uncertaintyMs = 1.5,
                observedAtUtcMs = 1_798_077_600_000L,
            ),
        )
        assertEquals(10_000_000L, timing.firstVideoPtsUs)
        assertEquals(1_798_077_600_060L, timing.firstFrameNodeUtcMs)
        assertEquals(1_798_077_600_040L, timing.firstFrameUtcMs)
        assertTrue(timing.firstFrameUtc.endsWith(".040Z"))

        // Crystal drift ppm between Start and Stop observations (6 ms drift over 600 s = 10 ppm).
        val drift = ClockSyncEstimator.computeDriftPpm(
            start = ClockSyncObservation("lan_ntp", 10.0, 1.5, 1_000_000L),
            stop = ClockSyncObservation("lan_ntp", 16.0, 1.5, 1_600_000L),
        )
        assertNotNull(drift)
        assertEquals(10.0, drift!!, 0.001)

        // USB-C audio interface classification + LTC designation + MAC scrubbing.
        val usbRoute = AudioRouteClassifier.classify(
            deviceType = AudioRouteClassifier.TYPE_USB_DEVICE,
            productName = "Zoom U-24 AA:BB:CC:DD:EE:FF",
            sampleRateHz = 48_000,
            channelCount = 2,
            ltcChannelDesignation = "ch1",
        )
        assertEquals("usb_audio_interface", usbRoute.routeCategory)
        assertTrue(usbRoute.isUsbAudioInterface)
        assertEquals("Zoom U-24", usbRoute.deviceLabel)
        assertEquals("left", usbRoute.ltcChannelDesignation)

        // Privacy sanitizer rejects raw UUIDs and MAC addresses in cameraAlias.
        val sanitized = TakeMetadataSanitizer.sanitizeIdentity(
            TakeIdentityPayload(
                showID = "11111111-2222-4333-8444-555555555555",
                showTitle = "Spring Gala",
                takeNumber = 2,
                scene = "Encore",
                cameraAlias = "7F3C2E10-9B41-4A12-9C7A-1234567890AB",
                cameraRole = "Wide",
            ),
            fallbackDeviceLabel = "Pixel 9 Pro",
        )
        assertNotNull(sanitized)
        assertNull(sanitized!!.cameraAlias)
        assertEquals("Wide", sanitized.cameraRole)
        assertEquals("Spring Gala", sanitized.showTitle)

        // Idempotent UUID cue merging deduplicates case-insensitively and ignores invalid IDs.
        val cueUuid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        val list1 = TakeMetadataSanitizer.mergeCueIdempotent(
            existing = emptyList(),
            payload = TakeCuePayload(id = cueUuid, label = "Song 1", cueType = "segment", elapsedSeconds = 5.0),
        )
        val list2 = TakeMetadataSanitizer.mergeCueIdempotent(
            existing = list1,
            payload = TakeCuePayload(id = cueUuid.uppercase(), label = "Song 1 (Updated)", cueType = "segment", elapsedSeconds = 5.0),
        )
        val list3 = TakeMetadataSanitizer.mergeCueIdempotent(
            existing = list2,
            payload = TakeCuePayload(id = "not-a-uuid", label = "Should Ignore"),
        )
        assertEquals(1, list3.size)
        assertEquals("Song 1 (Updated)", list3[0].label)
    }
}
