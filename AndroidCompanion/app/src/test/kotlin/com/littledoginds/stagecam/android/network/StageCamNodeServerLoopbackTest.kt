package com.littledoginds.stagecam.android.network

import com.littledoginds.stagecam.android.camera.PreviewApplyResult
import com.littledoginds.stagecam.android.camera.PreviewDemand
import com.littledoginds.stagecam.android.camera.RecordingSafetyStateMachine
import com.littledoginds.stagecam.android.camera.TelemetrySnapshot
import com.littledoginds.stagecam.android.protocol.ClockSyncEstimator
import com.littledoginds.stagecam.android.protocol.IncrementalFrameDecoder
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.PhoneThermalState
import com.littledoginds.stagecam.android.protocol.PreviewFrame
import com.littledoginds.stagecam.android.protocol.StageCamCommand
import com.littledoginds.stagecam.android.protocol.StageCamEvent
import com.littledoginds.stagecam.android.protocol.StageCamFrameCodec
import com.littledoginds.stagecam.android.protocol.StageCamProtocol
import com.littledoginds.stagecam.android.protocol.WireFrame
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

class StageCamNodeServerLoopbackTest {

    private class TestFrameReader(private val socket: Socket) {
        private val decoder = IncrementalFrameDecoder()
        private val queue = ArrayDeque<WireFrame>()
        private val buf = ByteArray(8192)

        fun nextWireFrame(): WireFrame {
            while (queue.isEmpty()) {
                val n = socket.getInputStream().read(buf)
                if (n <= 0) error("Unexpected EOF while waiting for WireFrame")
                for (frame in decoder.append(buf, 0, n)) {
                    queue.addLast(frame)
                }
            }
            return queue.removeFirst()
        }

        fun nextEvent(): StageCamEvent {
            while (true) {
                val frame = nextWireFrame()
                if (frame is WireFrame.ControlJson) {
                    return StageCamFrameCodec.decodeEvent(frame.payload)
                }
            }
        }

        fun nextPreview(): PreviewFrame {
            while (true) {
                val frame = nextWireFrame()
                if (frame is WireFrame.Preview) {
                    return frame.frame
                }
            }
        }
    }

    @Test
    fun loopbackHandshakeClockSyncLensSwitchPreviewAndDisconnectSafety() {
        var hwStopCount = 0
        val disconnectLatch = CountDownLatch(1)
        val sm = RecordingSafetyStateMachine(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AB",
            deviceName = "Galaxy S25 Ultra",
            modelName = "Samsung SM-S938U",
            osVersion = "Android 15 (API 35)",
            availableLenses = listOf(
                PhoneLensDescriptor(PhoneCameraLens.ULTRA_WIDE, "0.6x", 0.6, "2", 13),
                PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "4", 24),
                PhoneLensDescriptor(PhoneCameraLens.TELEPHOTO, "3x", 3.0, "5", 67),
                PhoneLensDescriptor(PhoneCameraLens.SUPER_TELEPHOTO, "5x", 5.0, "6", 111),
            ),
        )

        var sawControllerConnect = false
        val server = StageCamNodeServer(
            stateMachine = sm,
            hooks = object : NodeHardwareHooks {
                override fun onStopRecording(): Result<Unit> {
                    hwStopCount++
                    return Result.success(Unit)
                }

                override fun onConnectedControllersChanged(controllerNames: List<String>) {
                    if (controllerNames.isNotEmpty()) {
                        sawControllerConnect = true
                    } else if (sawControllerConnect) {
                        disconnectLatch.countDown()
                    }
                }
            },
            authTokenProvider = { "stage-2026" },
            telemetryIntervalMs = 0L,
            wallClockMs = { 1_766_422_200_050L },
        )

        val port = server.start(preferredPort = 0)
        try {
            // 1. Authenticate, verify welcome, clock sync ping/pong, switch to 5x, start recording, receive preview.
            val takeID: String
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                val out = sock.getOutputStream()

                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.Hello(
                            protocolVersion = 1,
                            controllerID = "11111111-2222-4333-8444-555555555555",
                            controllerName = "StageCam iPad",
                            authToken = "stage-2026",
                        )
                    )
                )
                out.flush()

                val welcome = reader.nextEvent() as StageCamEvent.Welcome
                assertEquals(1, welcome.protocolVersion)
                assertFalse(welcome.status.isRecording)
                assertEquals(4, welcome.status.availableLenses.size)

                // Clock sync ping/pong returns t2/t3 node timestamps.
                out.write(StageCamFrameCodec.encodeCommand(StageCamCommand.Ping(timestampMs = 1_766_422_200_000L)))
                out.flush()
                val pong = reader.nextEvent() as StageCamEvent.Pong
                assertEquals(1_766_422_200_000L, pong.timestampMs)
                assertEquals(1_766_422_200_050L, pong.nodeReceiveTimestampMs)
                assertEquals(1_766_422_200_050L, pong.nodeTransmitTimestampMs)
                val est = ClockSyncEstimator().recordExchange(
                    t1ControllerSendMs = pong.timestampMs,
                    t2NodeReceiveMs = pong.nodeReceiveTimestampMs!!,
                    t3NodeTransmitMs = pong.nodeTransmitTimestampMs!!,
                    t4ControllerReceiveMs = 1_766_422_200_004L,
                )
                assertEquals(48.0, est!!.offsetMs, 0.001)

                // Switch physical lens to 5x Super Telephoto.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.SelectLens(
                            requestID = "22222222-3333-4444-8555-666666666666",
                            lens = PhoneCameraLens.SUPER_TELEPHOTO,
                        )
                    )
                )
                out.flush()
                val lensReply = reader.nextEvent() as StageCamEvent.CommandReply
                assertTrue(lensReply.accepted)
                assertEquals(PhoneCameraLens.SUPER_TELEPHOTO, lensReply.status?.activeLens)

                // Start recording.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartRecording(requestID = "33333333-4444-4555-8666-777777777777")
                    )
                )
                out.flush()
                var startReply: StageCamEvent.CommandReply? = null
                while (startReply == null) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "startRecording") {
                        startReply = ev
                    }
                }
                assertTrue(startReply.accepted)
                assertTrue(startReply.status!!.isRecording)
                takeID = startReply.status!!.activeTakeID!!
                assertNotNull(takeID)

                // requireStopped = true while active MUST be rejected with already_recording.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartRecording(
                            requestID = "44444444-5555-4666-8777-888888888888",
                            requireStopped = true,
                        )
                    )
                )
                out.flush()
                var guardReply: StageCamEvent.CommandReply? = null
                while (guardReply == null) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.requestID == "44444444-5555-4666-8777-888888888888") {
                        guardReply = ev
                    }
                }
                assertFalse(guardReply.accepted)
                assertEquals("already_recording", guardReply.errorCode)

                // Wrong expectedTakeID MUST be rejected with take_mismatch.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StopRecording(
                            requestID = "55555555-6666-4777-8888-999999999999",
                            expectedTakeID = "00000000-0000-4000-8000-000000000000",
                        )
                    )
                )
                out.flush()
                var mismatchReply: StageCamEvent.CommandReply? = null
                while (mismatchReply == null) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.requestID == "55555555-6666-4777-8888-999999999999") {
                        mismatchReply = ev
                    }
                }
                assertFalse(mismatchReply.accepted)
                assertEquals("take_mismatch", mismatchReply.errorCode)
                assertTrue(sm.currentStatus().isRecording)

                // Request preview and verify binary JPEG frame delivery over the same TCP stream.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartPreview(
                            requestID = "66666666-7777-4888-8999-AAAAAAAAAAAA",
                            maxFPS = 5,
                            maxWidth = 640,
                            jpegQuality = 0.45,
                        )
                    )
                )
                out.flush()
                while (true) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "startPreview") break
                }
                val sampleJpeg = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0x11, 0x22, 0xFF.toByte(), 0xD9.toByte())
                server.broadcastPreviewFrame(
                    PreviewFrame(
                        sequence = 9L,
                        width = 640,
                        height = 360,
                        codec = StageCamProtocol.PreviewCodec.JPEG,
                        data = sampleJpeg,
                    )
                )
                val receivedPreview = reader.nextPreview()
                assertEquals(9L, receivedPreview.sequence)
                assertEquals(640, receivedPreview.width)
                assertEquals(360, receivedPreview.height)
                assertArrayEquals(sampleJpeg, receivedPreview.data)
            }

            // 2. Controller socket closed abruptly — HARD SAFETY RULE: recording MUST continue!
            assertTrue(disconnectLatch.await(2, TimeUnit.SECONDS))
            assertTrue(sm.currentStatus().isRecording)
            assertEquals(takeID, sm.currentStatus().activeTakeID)
            assertEquals(0, hwStopCount)

            // 3. Framing error from a rogue client closes that socket WITHOUT stopping active recording.
            Socket("127.0.0.1", port).use { rogue ->
                rogue.soTimeout = 3_000
                val reader = TestFrameReader(rogue)
                rogue.getOutputStream().apply {
                    write(byteArrayOf(0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x02))
                    flush()
                }
                val err = reader.nextEvent() as StageCamEvent.ErrorEvent
                assertEquals("framing_error", err.code)
            }
            assertTrue(sm.currentStatus().isRecording)
            assertEquals(0, hwStopCount)

            // 4. Reconnecting controller receives welcome with live isRecording=true & same activeTakeID.
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                val out = sock.getOutputStream()

                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.Hello(
                            protocolVersion = 1,
                            controllerID = "11111111-2222-4333-8444-555555555555",
                            controllerName = "StageCam iPad",
                            authToken = "stage-2026",
                        )
                    )
                )
                out.flush()
                val welcome = reader.nextEvent() as StageCamEvent.Welcome
                assertTrue(welcome.status.isRecording)
                assertEquals(takeID, welcome.status.activeTakeID)
            }
        } finally {
            server.stop()
        }

        // Even stopping the LAN TCP listener itself MUST NEVER stop recording!
        assertTrue(sm.currentStatus().isRecording)
        assertEquals(0, hwStopCount)
    }

    @Test
    fun rejectsWrongPasscodeUnsupportedVersionAndUnauthenticatedCommands() {
        val sm = RecordingSafetyStateMachine(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AB",
            deviceName = "Pixel 9 Pro",
            modelName = "Google Pixel 9 Pro",
            osVersion = "Android 15 (API 35)",
            availableLenses = listOf(PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "0", 24)),
        )
        val server = StageCamNodeServer(
            stateMachine = sm,
            authTokenProvider = { "secret-pin" },
            telemetryIntervalMs = 0L,
        )
        val port = server.start(preferredPort = 0)
        try {
            // Wrong passcode -> unauthorized error.
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                sock.getOutputStream().apply {
                    write(
                        StageCamFrameCodec.encodeCommand(
                            StageCamCommand.Hello(1, "11111111-2222-4333-8444-555555555555", "Bad", "wrong")
                        )
                    )
                    flush()
                }
                val err = reader.nextEvent() as StageCamEvent.ErrorEvent
                assertEquals("unauthorized", err.code)
            }

            // Unsupported protocol version -> unsupported_version error.
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                sock.getOutputStream().apply {
                    write(
                        StageCamFrameCodec.encodeCommand(
                            StageCamCommand.Hello(99, "11111111-2222-4333-8444-555555555555", "Future", "secret-pin")
                        )
                    )
                    flush()
                }
                val err = reader.nextEvent() as StageCamEvent.ErrorEvent
                assertEquals("unsupported_version", err.code)
            }

            // Unauthenticated command before hello -> rejected with unauthenticated and recording untouched.
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                sock.getOutputStream().apply {
                    write(
                        StageCamFrameCodec.encodeCommand(
                            StageCamCommand.StartRecording("99999999-AAAA-4BBB-8CCC-DDDDDDDDDDDD")
                        )
                    )
                    flush()
                }
                val reply = reader.nextEvent() as StageCamEvent.CommandReply
                assertFalse(reply.accepted)
                assertEquals("unauthenticated", reply.errorCode)
                assertFalse(sm.currentStatus().isRecording)
            }
        } finally {
            server.stop()
        }
    }

    @Test
    fun midRecordingPreviewDeferralRepliesHonestlyAndResumesAfterStop() {
        val sm = RecordingSafetyStateMachine(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AC",
            deviceName = "Pixel 9 Pro",
            modelName = "Google Pixel 9 Pro",
            osVersion = "Android 15 (API 35)",
            availableLenses = listOf(PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "0", 24)),
        )
        val previewSurfaceAttached = AtomicBoolean(false)
        val observedDemands = CopyOnWriteArrayList<PreviewDemand>()
        val server = StageCamNodeServer(
            stateMachine = sm,
            hooks = object : NodeHardwareHooks {
                override fun onPreviewDemandChanged(demand: PreviewDemand): PreviewApplyResult {
                    observedDemands += demand
                    if (!demand.enabled) {
                        if (!sm.currentStatus().isRecording) {
                            previewSurfaceAttached.set(false)
                        }
                        return PreviewApplyResult.STOPPED
                    }
                    return if (sm.currentStatus().isRecording && !previewSurfaceAttached.get()) {
                        PreviewApplyResult.DEFERRED_WHILE_RECORDING
                    } else {
                        previewSurfaceAttached.set(true)
                        PreviewApplyResult.ACTIVE
                    }
                }
            },
            telemetryIntervalMs = 0L,
        )

        val port = server.start(preferredPort = 0)
        try {
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                val out = sock.getOutputStream()

                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.Hello(1, "11111111-2222-4333-8444-555555555555", "iPad", null)
                    )
                )
                out.flush()
                reader.nextEvent() as StageCamEvent.Welcome

                // Start recording with no preview surface attached.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartRecording(requestID = "AAAA1111-2222-4333-8444-555555555555")
                    )
                )
                out.flush()
                var startReply: StageCamEvent.CommandReply? = null
                while (startReply == null) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "startRecording") {
                        startReply = ev
                    }
                }
                assertTrue(startReply.accepted)
                assertTrue(sm.currentStatus().isRecording)

                // Requesting preview mid-recording without attached surface MUST reply accepted=false (preview_deferred).
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartPreview(
                            requestID = "BBBB1111-2222-4333-8444-555555555555",
                            maxFPS = 5,
                            maxWidth = 640,
                            jpegQuality = 0.45,
                        )
                    )
                )
                out.flush()
                var previewReply: StageCamEvent.CommandReply? = null
                while (previewReply == null) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "startPreview") {
                        previewReply = ev
                    }
                }
                assertFalse(previewReply.accepted)
                assertEquals("preview_deferred", previewReply.errorCode)
                assertFalse(previewReply.status!!.isPreviewStreaming)
                assertTrue(sm.currentStatus().isRecording)

                // Once recording stops, StopReply arrives immediately and deferred preview resumes cleanly via Status.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StopRecording(requestID = "CCCC1111-2222-4333-8444-555555555555")
                    )
                )
                out.flush()
                var stopReply: StageCamEvent.CommandReply? = null
                while (stopReply == null) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "stopRecording") {
                        stopReply = ev
                    }
                }
                assertTrue(stopReply.accepted)
                assertFalse(stopReply.status!!.isRecording)

                var restoredStreaming = stopReply.status!!.isPreviewStreaming
                while (!restoredStreaming) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.Status && ev.status.isPreviewStreaming) {
                        restoredStreaming = true
                    }
                }
                assertTrue(restoredStreaming)
                assertTrue(previewSurfaceAttached.get())
            }
        } finally {
            server.stop()
        }
    }

    @Test
    fun unavailablePreviewRetriesAfterCameraRecoveryWithoutStaleCacheLockout() {
        val sm = RecordingSafetyStateMachine(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AE",
            deviceName = "Pixel 9 Pro",
            modelName = "Google Pixel 9 Pro",
            osVersion = "Android 15 (API 35)",
            availableLenses = listOf(PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "0", 24)),
        )
        val cameraOpen = AtomicBoolean(false)
        val server = StageCamNodeServer(
            stateMachine = sm,
            hooks = object : NodeHardwareHooks {
                override fun onPreviewDemandChanged(demand: PreviewDemand): PreviewApplyResult {
                    if (!demand.enabled) return PreviewApplyResult.STOPPED
                    return if (cameraOpen.get()) PreviewApplyResult.ACTIVE else PreviewApplyResult.UNAVAILABLE
                }
            },
            telemetryIntervalMs = 0L,
        )

        val port = server.start(preferredPort = 0)
        try {
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                val out = sock.getOutputStream()

                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.Hello(1, "11111111-2222-4333-8444-555555555555", "iPad", null)
                    )
                )
                out.flush()
                reader.nextEvent() as StageCamEvent.Welcome

                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartPreview("12341111-2222-4333-8444-555555555555", 5, 640, 0.45)
                    )
                )
                out.flush()
                val reply = reader.nextEvent() as StageCamEvent.CommandReply
                assertFalse(reply.accepted)
                assertEquals("preview_unavailable", reply.errorCode)
                assertFalse(sm.currentStatus().isPreviewStreaming)

                // Once Camera2 opens, unchanged NOMINAL telemetry MUST retry hardware and restore streaming.
                cameraOpen.set(true)
                server.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.NOMINAL))
                assertTrue(sm.currentStatus().isPreviewStreaming)

                // If Camera2 later loses its session, cached preview success is invalidated immediately
                // and unchanged telemetry retries recovery once camera is healthy again.
                cameraOpen.set(false)
                server.onCaptureSessionLost()
                assertFalse(sm.currentStatus().isPreviewStreaming)
                cameraOpen.set(true)
                server.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.NOMINAL))
                assertTrue(sm.currentStatus().isPreviewStreaming)
            }
        } finally {
            server.stop()
        }
    }

    @Test
    fun criticalHeatHaltsHardwarePreviewWithoutStoppingRecordingAndRestoresOnCoolDown() {
        val sm = RecordingSafetyStateMachine(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AD",
            deviceName = "Galaxy S25 Ultra",
            modelName = "Samsung SM-S938U",
            osVersion = "Android 15 (API 35)",
            availableLenses = listOf(PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "0", 24)),
        )
        val hardwareDemands = CopyOnWriteArrayList<PreviewDemand>()
        val server = StageCamNodeServer(
            stateMachine = sm,
            hooks = object : NodeHardwareHooks {
                override fun onPreviewDemandChanged(demand: PreviewDemand): PreviewApplyResult {
                    hardwareDemands += demand
                    return if (demand.enabled) PreviewApplyResult.ACTIVE else PreviewApplyResult.STOPPED
                }
            },
            telemetryIntervalMs = 0L,
        )

        val port = server.start(preferredPort = 0)
        try {
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = TestFrameReader(sock)
                val out = sock.getOutputStream()

                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.Hello(1, "11111111-2222-4333-8444-555555555555", "iPad", null)
                    )
                )
                out.flush()
                reader.nextEvent() as StageCamEvent.Welcome

                // Start preview, then start recording.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartPreview("DDDD1111-2222-4333-8444-555555555555", 5, 640, 0.45)
                    )
                )
                out.flush()
                while (true) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "startPreview") {
                        assertTrue(ev.accepted)
                        break
                    }
                }
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartRecording("EEEE1111-2222-4333-8444-555555555555")
                    )
                )
                out.flush()
                while (true) {
                    val ev = reader.nextEvent()
                    if (ev is StageCamEvent.CommandReply && ev.command == "startRecording") {
                        assertTrue(ev.accepted)
                        break
                    }
                }

                // Trigger CRITICAL heat: hardware MUST receive enabled=false, recording MUST stay active.
                hardwareDemands.clear()
                server.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.CRITICAL))
                assertEquals(listOf(PreviewDemand(enabled = false)), hardwareDemands.toList())
                assertTrue(sm.currentStatus().isRecording)
                assertFalse(sm.currentStatus().isPreviewStreaming)

                // Even if an in-flight preview frame reaches broadcastPreviewFrame, it is dropped while CRITICAL.
                val jpeg = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0x42, 0xFF.toByte(), 0xD9.toByte())
                server.broadcastPreviewFrame(
                    PreviewFrame(1L, 640, 360, StageCamProtocol.PreviewCodec.JPEG, jpeg)
                )

                // A new StartPreview under CRITICAL heat honestly returns thermal_critical, AND
                // inspecting raw wire frames proves sequence 1 was NEVER transmitted over TCP.
                out.write(
                    StageCamFrameCodec.encodeCommand(
                        StageCamCommand.StartPreview("FFFF1111-2222-4333-8444-555555555555", 5, 640, 0.45)
                    )
                )
                out.flush()
                var criticalReply: StageCamEvent.CommandReply? = null
                while (criticalReply == null) {
                    val raw = reader.nextWireFrame()
                    assertFalse("Preview frame must not be delivered during CRITICAL heat", raw is WireFrame.Preview)
                    if (raw is WireFrame.ControlJson) {
                        val ev = StageCamFrameCodec.decodeEvent(raw.payload)
                        if (ev is StageCamEvent.CommandReply && ev.requestID == "FFFF1111-2222-4333-8444-555555555555") {
                            criticalReply = ev
                        }
                    }
                }
                assertFalse(criticalReply.accepted)
                assertEquals("thermal_critical", criticalReply.errorCode)

                // Cool-down to NOMINAL cleanly restores hardware preview demand and frame delivery.
                hardwareDemands.clear()
                server.updateTelemetry(TelemetrySnapshot(thermalState = PhoneThermalState.NOMINAL))
                assertEquals(1, hardwareDemands.size)
                assertTrue(hardwareDemands[0].enabled)
                assertEquals(5, hardwareDemands[0].maxFPS)
                assertTrue(sm.currentStatus().isPreviewStreaming)
                assertTrue(sm.currentStatus().isRecording)

                server.broadcastPreviewFrame(
                    PreviewFrame(2L, 640, 360, StageCamProtocol.PreviewCodec.JPEG, jpeg)
                )
                val restoredFrame = reader.nextPreview()
                assertEquals(2L, restoredFrame.sequence)
                assertArrayEquals(jpeg, restoredFrame.data)
            }
        } finally {
            server.stop()
        }
    }

    @Test
    fun slowClientOutboundQueueBoundsTelemetryDropsStalePreReplyStatusAndDropsPausedPreview() {
        val executor = Executors.newSingleThreadExecutor()
        val firstWriteStarted = CountDownLatch(1)
        val allowWritesToProceed = CountDownLatch(1)
        val previewAllowed = AtomicBoolean(true)
        val delivered = CopyOnWriteArrayList<String>()
        val allDelivered = CountDownLatch(7) // 1 blocker + 2 critical replies + 4 newest post-reply telemetry

        val queue = ClientOutboundQueue(
            maxTelemetryQueueDepth = 4,
            writeExecutor = executor,
            writeFrame = { bytes ->
                val label = bytes.toString(Charsets.UTF_8)
                if (label == "blocker") {
                    firstWriteStarted.countDown()
                    allowWritesToProceed.await(3, TimeUnit.SECONDS)
                }
                delivered += label
                allDelivered.countDown()
                true
            },
            canSendPreview = { previewAllowed.get() },
        )

        try {
            // Stall writer on the first frame to simulate a slow TCP socket.
            queue.enqueueTelemetry("blocker".toByteArray(Charsets.UTF_8), revision = 0L)
            assertTrue(firstWriteStarted.await(2, TimeUnit.SECONDS))

            // Flood 50 periodic telemetry snapshots (revisions 1..50): bounded to 4, 46 oldest dropped.
            for (i in 1..50) {
                queue.enqueueTelemetry("telemetry-old-$i".toByteArray(Charsets.UTF_8), revision = i.toLong())
            }
            assertEquals(4, queue.pendingTelemetryCount)
            assertEquals(46L, queue.droppedTelemetryCount)

            // Queue a preview frame, then simulate thermal pause / stopPreview -> stale preview MUST NOT transmit.
            queue.enqueuePreview("stale-preview".toByteArray(Charsets.UTF_8))
            previewAllowed.set(false)
            queue.clearPendingPreview()

            // Enqueue critical recording replies at revision 50: discards ONLY older/equal telemetry (<= 50)
            // while preserving any newer telemetry (> 50) that arrives after the reply snapshot!
            queue.enqueueControl("reply-startRecording".toByteArray(Charsets.UTF_8), statusRevision = 50L)
            assertEquals(0, queue.pendingTelemetryCount)
            assertEquals(50L, queue.droppedTelemetryCount)

            // Late-arriving stale telemetry (revision 49 < 50) is discarded immediately.
            queue.enqueueTelemetry("telemetry-stale-49".toByteArray(Charsets.UTF_8), revision = 49L)
            assertEquals(0, queue.pendingTelemetryCount)
            assertEquals(51L, queue.droppedTelemetryCount)

            queue.enqueueControl("reply-stopRecording".toByteArray(Charsets.UTF_8), statusRevision = 50L)
            assertEquals(2, queue.pendingControlCount)

            // Newer post-reply telemetry (revisions 51..56) is preserved and bounded at 4 (dropping oldest 2 of 6).
            for (i in 51..56) {
                queue.enqueueTelemetry("telemetry-new-$i".toByteArray(Charsets.UTF_8), revision = i.toLong())
            }
            assertEquals(4, queue.pendingTelemetryCount)
            assertEquals(53L, queue.droppedTelemetryCount)

            // Unblock slow socket and verify ordering, zero dropped replies, and zero stale preview frames.
            allowWritesToProceed.countDown()
            assertTrue(allDelivered.await(3, TimeUnit.SECONDS))

            assertEquals(
                listOf(
                    "blocker",
                    "reply-startRecording",
                    "reply-stopRecording",
                    "telemetry-new-53",
                    "telemetry-new-54",
                    "telemetry-new-55",
                    "telemetry-new-56",
                ),
                delivered.toList(),
            )
            assertFalse(delivered.contains("stale-preview"))

            // Verify control queue overflow closes a stalled rogue client without unbounded growth.
            val overflowClosed = AtomicBoolean(false)
            val overflowStart = CountDownLatch(1)
            val releaseOverflow = CountDownLatch(1)
            val boundedControlQueue = ClientOutboundQueue(
                maxTelemetryQueueDepth = 2,
                maxControlQueueDepth = 3,
                writeExecutor = executor,
                writeFrame = { bytes ->
                    if (bytes.toString(Charsets.UTF_8) == "hold") {
                        overflowStart.countDown()
                        releaseOverflow.await(3, TimeUnit.SECONDS)
                    }
                    true
                },
                onWriteFailed = { overflowClosed.set(true) },
            )
            try {
                boundedControlQueue.enqueueControl("hold".toByteArray(Charsets.UTF_8))
                assertTrue(overflowStart.await(2, TimeUnit.SECONDS))
                boundedControlQueue.enqueueControl("c1".toByteArray(Charsets.UTF_8))
                boundedControlQueue.enqueueControl("c2".toByteArray(Charsets.UTF_8))
                boundedControlQueue.enqueueControl("c3".toByteArray(Charsets.UTF_8))
                assertFalse(overflowClosed.get())
                boundedControlQueue.enqueueControl("c4-overflow".toByteArray(Charsets.UTF_8))
                assertTrue(overflowClosed.get())
                assertTrue(boundedControlQueue.isClosed)
            } finally {
                releaseOverflow.countDown()
                boundedControlQueue.close()
            }

            // Verify preview frames arriving while a preview write is actively in flight are dropped immediately.
            previewAllowed.set(true)
            val previewInFlightStarted = CountDownLatch(1)
            val releasePreviewWrite = CountDownLatch(1)
            val previewDelivered = CopyOnWriteArrayList<String>()
            val previewDone = CountDownLatch(1)
            val previewQueue = ClientOutboundQueue(
                maxTelemetryQueueDepth = 4,
                writeExecutor = executor,
                writeFrame = { bytes ->
                    val label = bytes.toString(Charsets.UTF_8)
                    if (label == "preview-1") {
                        previewInFlightStarted.countDown()
                        releasePreviewWrite.await(3, TimeUnit.SECONDS)
                    }
                    previewDelivered += label
                    previewDone.countDown()
                    true
                },
            )
            try {
                previewQueue.enqueuePreview("preview-1".toByteArray(Charsets.UTF_8))
                assertTrue(previewInFlightStarted.await(2, TimeUnit.SECONDS))
                previewQueue.enqueuePreview("preview-2-dropped".toByteArray(Charsets.UTF_8))
                assertEquals(1L, previewQueue.droppedPreviewCount)
                releasePreviewWrite.countDown()
                assertTrue(previewDone.await(2, TimeUnit.SECONDS))
                assertEquals(listOf("preview-1"), previewDelivered.toList())
            } finally {
                previewQueue.close()
            }
        } finally {
            queue.close()
            executor.shutdownNow()
        }
    }
}
