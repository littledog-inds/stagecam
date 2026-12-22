package com.littledoginds.stagecam.android.network

import com.littledoginds.stagecam.android.camera.RecordingSafetyStateMachine
import com.littledoginds.stagecam.android.protocol.ClockSyncEstimator
import com.littledoginds.stagecam.android.protocol.IncrementalFrameDecoder
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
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
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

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
}
