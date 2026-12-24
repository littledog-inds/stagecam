package com.littledoginds.stagecam.android.camera

import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PhoneThermalState
import com.littledoginds.stagecam.android.protocol.PresetResolution
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RecordingSafetyStateMachineTest {

    private fun makeStateMachine(
        nowRef: LongArray = longArrayOf(1_000_000L),
        takeIds: ArrayDeque<String> = ArrayDeque(listOf("TAKE-1", "TAKE-2")),
    ): RecordingSafetyStateMachine = RecordingSafetyStateMachine(
        nodeID = "NODE-ANDROID-01",
        deviceName = "Galaxy S25 Ultra",
        modelName = "Samsung SM-S938U",
        osVersion = "Android 15 (API 35)",
        availableLenses = listOf(
            PhoneLensDescriptor(PhoneCameraLens.ULTRA_WIDE, "0.6x", 0.6, "2", 13),
            PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "4", 24),
            PhoneLensDescriptor(PhoneCameraLens.TELEPHOTO, "3x", 3.0, "5", 67),
            PhoneLensDescriptor(PhoneCameraLens.SUPER_TELEPHOTO, "5x", 5.0, "6", 111),
        ),
        clockNowMs = { nowRef[0] },
        takeIdFactory = { takeIds.removeFirst() },
    )

    @Test
    fun separateStartStopAreIdempotentAndNeverToggle() {
        val now = longArrayOf(10_000L)
        val sm = makeStateMachine(nowRef = now)
        var hwStarts = 0
        var hwStops = 0

        val start1 = sm.startRecording { hwStarts++; Result.success(Unit) }
        assertTrue(start1.accepted)
        assertTrue(start1.status.isRecording)
        assertEquals("TAKE-1", start1.status.activeTakeID)
        assertEquals(1, hwStarts)

        // Second startRecording MUST NOT stop recording or start a second hardware session.
        now[0] = 25_000L
        val start2 = sm.startRecording(requireStopped = false) { hwStarts++; Result.success(Unit) }
        assertTrue(start2.accepted)
        assertTrue(start2.status.isRecording)
        assertEquals(15, start2.status.recordingElapsedSeconds)
        assertEquals(1, hwStarts)
        assertEquals(0, hwStops)

        // Capability test guard (requireStopped = true) rejects hijacking an active take.
        val testStart = sm.startRecording(requireStopped = true) { hwStarts++; Result.success(Unit) }
        assertFalse(testStart.accepted)
        assertEquals("already_recording", testStart.errorCode)
        assertTrue(sm.currentStatus().isRecording)

        // Stop with wrong expectedTakeID is rejected without touching recording.
        val badStop = sm.stopRecording(expectedTakeID = "WRONG-TAKE") { hwStops++; Result.success(Unit) }
        assertFalse(badStop.accepted)
        assertEquals("take_mismatch", badStop.errorCode)
        assertTrue(sm.currentStatus().isRecording)
        assertEquals(0, hwStops)

        // Stop with matching expectedTakeID stops cleanly.
        val stop1 = sm.stopRecording(expectedTakeID = "TAKE-1") { hwStops++; Result.success(Unit) }
        assertTrue(stop1.accepted)
        assertFalse(stop1.status.isRecording)
        assertNull(stop1.status.activeTakeID)
        assertEquals(1, hwStops)

        // Second stopRecording MUST NOT toggle/start recording.
        val stop2 = sm.stopRecording { hwStops++; Result.success(Unit) }
        assertTrue(stop2.accepted)
        assertFalse(stop2.status.isRecording)
        assertEquals(1, hwStarts)
        assertEquals(1, hwStops)
    }

    @Test
    fun controllerDisconnectNeverStopsRecordingAndLensFormatChangesAreBlockedWhileRolling() {
        val sm = makeStateMachine()
        assertTrue(sm.startRecording().accepted)
        sm.setClientPreview("controller-1", enabled = true, maxFPS = 5, maxWidth = 640, jpegQuality = 0.45)
        assertTrue(sm.currentStatus().isPreviewStreaming)

        // Disconnecting single or all controllers pauses preview demand ONLY — recording keeps rolling!
        val demandAfterOne = sm.onControllerDisconnected("controller-1")
        assertFalse(demandAfterOne.enabled)
        assertTrue(sm.currentStatus().isRecording)
        assertEquals("TAKE-1", sm.currentStatus().activeTakeID)

        val demandAfterAll = sm.onAllControllersDisconnected()
        assertFalse(demandAfterAll.enabled)
        assertTrue(sm.currentStatus().isRecording)

        // Lens & format switches are blocked while recording.
        val blockedLens = sm.selectLens(PhoneCameraLens.SUPER_TELEPHOTO)
        assertFalse(blockedLens.accepted)
        assertEquals("recording_active", blockedLens.errorCode)
        assertEquals(PhoneCameraLens.WIDE, sm.currentStatus().activeLens)

        val blockedFormat = sm.setFormat(PresetResolution.P1080, 60)
        assertFalse(blockedFormat.accepted)
        assertEquals("recording_active", blockedFormat.errorCode)
        assertEquals(PresetResolution.P4K, sm.currentStatus().resolution)

        // Critical thermal pressure pauses preview while recording stays active.
        sm.setClientPreview("controller-2", enabled = true)
        sm.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.CRITICAL))
        assertFalse(sm.currentStatus().isPreviewStreaming)
        assertTrue(sm.currentStatus().isRecording)
    }

    @Test
    fun segmentRollPolicyRollsStrictlyOnIdrKeyframesAfterInterval() {
        val policy = SegmentRollPolicy(fragmentIntervalSeconds = 2.0)

        // First frame anchors segment 0 start PTS at 1_000_000 us.
        assertFalse(policy.shouldRollBeforeSample(isKeyFrame = true, presentationTimeUs = 1_000_000L))
        // Before 2 s elapsed: do not roll even on keyframe.
        assertFalse(policy.shouldRollBeforeSample(isKeyFrame = true, presentationTimeUs = 2_500_000L))
        // After 2 s elapsed on non-keyframe (P-frame): wait for next IDR keyframe!
        assertFalse(policy.shouldRollBeforeSample(isKeyFrame = false, presentationTimeUs = 3_100_000L))
        // Next IDR keyframe >= 2 s rolls cleanly.
        assertTrue(policy.shouldRollBeforeSample(isKeyFrame = true, presentationTimeUs = 3_200_000L))

        policy.markSegmentFinalized("seg_00000.mp4", nextSegmentStartPtsUs = 3_200_000L)
        assertEquals(1, policy.currentSegmentIndex)
        assertEquals(listOf("seg_00000.mp4"), policy.finalizedSegments)

        // A failed roll advances the anchor & index without inserting a corrupt filename or spinning.
        policy.advanceAfterFailedRoll(nextSegmentStartPtsUs = 5_400_000L)
        assertEquals(2, policy.currentSegmentIndex)
        assertFalse(policy.shouldRollBeforeSample(isKeyFrame = true, presentationTimeUs = 6_000_000L))
        assertEquals(listOf("seg_00000.mp4"), policy.finalizedSegments)

        policy.markFinalSegmentClosed("seg_00002.mp4")
        assertEquals(listOf("seg_00000.mp4", "seg_00002.mp4"), policy.finalizedSegments)
        assertNotNull(policy.finalizedSegments.lastOrNull())
    }

    @Test
    fun transitionInFlightRejectsConcurrentCommandsWithoutBlockingStatusReads() {
        val sm = makeStateMachine()
        val enteredHardware = java.util.concurrent.CountDownLatch(1)
        val allowFinish = java.util.concurrent.CountDownLatch(1)
        var startOutcome: CommandOutcome? = null

        val worker = Thread {
            startOutcome = sm.startRecording {
                enteredHardware.countDown()
                allowFinish.await(2, java.util.concurrent.TimeUnit.SECONDS)
                Result.success(Unit)
            }
        }
        worker.start()
        assertTrue(enteredHardware.await(2, java.util.concurrent.TimeUnit.SECONDS))

        // While hardware I/O is blocked, currentStatus() returns immediately and concurrent commands get "busy".
        assertFalse(sm.currentStatus().isRecording)
        val concurrentStart = sm.startRecording()
        assertFalse(concurrentStart.accepted)
        assertEquals("busy", concurrentStart.errorCode)

        allowFinish.countDown()
        worker.join(2_000)
        assertTrue(startOutcome!!.accepted)
        assertTrue(sm.currentStatus().isRecording)

        // Updating videoCodec after H.264 fallback is reflected immediately in status telemetry.
        sm.updateVideoCodec("h264")
        assertEquals("h264", sm.currentStatus().videoCodec)
    }

    @Test
    fun criticalThermalHaltsPreviewDemandAndCoolDownRestoresWithoutStoppingRecording() {
        val sm = makeStateMachine()
        assertTrue(sm.startRecording().accepted)
        val initialDemand = sm.setClientPreview("controller-1", enabled = true, maxFPS = 5, maxWidth = 640, jpegQuality = 0.45)
        assertTrue(initialDemand.enabled)
        assertEquals(5, initialDemand.maxFPS)
        assertTrue(sm.currentStatus().isPreviewStreaming)

        // Critical thermal pressure MUST emit disabled PreviewDemand while keeping recording active.
        val criticalDemand = sm.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.CRITICAL))
        assertFalse(criticalDemand.enabled)
        assertFalse(sm.currentStatus().isPreviewStreaming)
        assertTrue(sm.currentStatus().isRecording)

        // Cool-down to SERIOUS restores preview throttled to 2 FPS.
        val seriousDemand = sm.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.SERIOUS))
        assertTrue(seriousDemand.enabled)
        assertEquals(2, seriousDemand.maxFPS)
        assertTrue(sm.currentStatus().isPreviewStreaming)
        assertTrue(sm.currentStatus().isRecording)

        // Cool-down to NOMINAL restores full requested 5 FPS.
        val nominalDemand = sm.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.NOMINAL))
        assertTrue(nominalDemand.enabled)
        assertEquals(5, nominalDemand.maxFPS)
        assertTrue(sm.currentStatus().isPreviewStreaming)
        assertTrue(sm.currentStatus().isRecording)

        // Hardware deferral while recording keeps status honest (isPreviewStreaming = false) until active again.
        sm.applyPreviewHardwareResult(PreviewApplyResult.DEFERRED_WHILE_RECORDING)
        assertFalse(sm.currentStatus().isPreviewStreaming)
        sm.applyPreviewHardwareResult(PreviewApplyResult.ACTIVE)
        assertTrue(sm.currentStatus().isPreviewStreaming)

        // When hardware confirmation is required (StageCamNodeServer mode), cool-down does NOT
        // optimistically report isPreviewStreaming=true until hardware confirms ACTIVE.
        sm.setRequireHardwarePreviewConfirmation(true)
        sm.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.CRITICAL))
        assertFalse(sm.currentStatus().isPreviewStreaming)
        val cooledDemand = sm.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.NOMINAL))
        assertTrue(cooledDemand.enabled)
        assertFalse(sm.currentStatus().isPreviewStreaming)
        sm.applyPreviewHardwareResult(PreviewApplyResult.ACTIVE)
        assertTrue(sm.currentStatus().isPreviewStreaming)
    }
}
