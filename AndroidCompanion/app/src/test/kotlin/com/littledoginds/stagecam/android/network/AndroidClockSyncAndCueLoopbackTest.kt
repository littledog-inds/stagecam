package com.littledoginds.stagecam.android.network

import com.littledoginds.stagecam.android.camera.RecordingSafetyStateMachine
import com.littledoginds.stagecam.android.camera.TakeIdentityMetadata
import com.littledoginds.stagecam.android.protocol.ClockSyncEstimate
import com.littledoginds.stagecam.android.protocol.ClockSyncObservation
import com.littledoginds.stagecam.android.protocol.IncrementalFrameDecoder
import com.littledoginds.stagecam.android.protocol.PhoneCameraLens
import com.littledoginds.stagecam.android.protocol.PhoneLensDescriptor
import com.littledoginds.stagecam.android.protocol.StageCamCommand
import com.littledoginds.stagecam.android.protocol.StageCamEvent
import com.littledoginds.stagecam.android.protocol.StageCamFrameCodec
import com.littledoginds.stagecam.android.protocol.TakeCuePayload
import com.littledoginds.stagecam.android.protocol.TakeIdentityPayload
import com.littledoginds.stagecam.android.protocol.WireFrame
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.Socket
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicReference

class AndroidClockSyncAndCueLoopbackTest {

    private class EventReader(private val socket: Socket) {
        private val decoder = IncrementalFrameDecoder()
        private val queue = ArrayDeque<WireFrame>()
        private val buf = ByteArray(8192)

        fun nextEvent(): StageCamEvent {
            while (true) {
                while (queue.isEmpty()) {
                    val n = socket.getInputStream().read(buf)
                    if (n <= 0) error("Unexpected EOF")
                    for (frame in decoder.append(buf, 0, n)) {
                        queue.addLast(frame)
                    }
                }
                val frame = queue.removeFirst()
                if (frame is WireFrame.ControlJson) {
                    return StageCamFrameCodec.decodeEvent(frame.payload)
                }
            }
        }

        fun awaitReply(requestID: String): StageCamEvent.CommandReply {
            while (true) {
                val ev = nextEvent()
                if (ev is StageCamEvent.CommandReply && ev.requestID == requestID) {
                    return ev
                }
            }
        }
    }

    @Test
    fun wiresStartStopClockSyncTakeIdentityAndIdempotentCuesWithoutStoppingOnMetadataErrors() {
        val nowMs = longArrayOf(1_798_077_600_000L)
        val sm = RecordingSafetyStateMachine(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AF",
            deviceName = "Pixel 9 Pro",
            modelName = "Google Pixel 9 Pro",
            osVersion = "Android 15 (API 35)",
            availableLenses = listOf(PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "0", 24)),
            clockNowMs = { nowMs[0] },
        )

        val capturedStartClock = AtomicReference<ClockSyncObservation?>(null)
        val capturedStopClock = AtomicReference<ClockSyncObservation?>(null)
        val capturedIdentity = AtomicReference<TakeIdentityMetadata?>(null)
        val deliveredCues = CopyOnWriteArrayList<TakeCuePayload>()

        val server = StageCamNodeServer(
            stateMachine = sm,
            hooks = object : NodeHardwareHooks {
                override fun onStartRecording(
                    takeID: String,
                    clockSyncStart: ClockSyncObservation?,
                    takeIdentity: TakeIdentityMetadata?,
                ): Result<Unit> {
                    capturedStartClock.set(clockSyncStart)
                    capturedIdentity.set(takeIdentity)
                    return Result.success(Unit)
                }

                override fun onStopRecording(clockSyncStop: ClockSyncObservation?): Result<Unit> {
                    capturedStopClock.set(clockSyncStop)
                    return Result.success(Unit)
                }

                override fun onCueAdded(cue: TakeCuePayload) {
                    deliveredCues += cue
                    // Metadata hook failure MUST NEVER stop or fail active recording.
                    if (cue.label == "ThrowOnPersist") {
                        throw RuntimeException("Simulated transient flash warning")
                    }
                }
            },
            telemetryIntervalMs = 0L,
            wallClockMs = { nowMs[0] },
        )

        val port = server.start(preferredPort = 0)
        try {
            Socket("127.0.0.1", port).use { sock ->
                sock.soTimeout = 3_000
                val reader = EventReader(sock)
                val out = sock.getOutputStream()

                fun send(cmd: StageCamCommand) {
                    out.write(StageCamFrameCodec.encodeCommand(cmd))
                    out.flush()
                }

                send(
                    StageCamCommand.Hello(
                        protocolVersion = 1,
                        controllerID = "11111111-2222-4333-8444-555555555555",
                        controllerName = "StageCam iPad",
                    )
                )
                reader.nextEvent() as StageCamEvent.Welcome

                // 1. Verified SyncClock updates stateMachine clockSyncEstimate & telemetry.
                send(
                    StageCamCommand.SyncClock(
                        requestID = "C1000000-0000-4000-8000-000000000001",
                        source = "lan_ntp",
                        offsetMs = 24.5,
                        uncertaintyMs = 1.8,
                        roundTripMs = 4L,
                        observedAtUtcMs = nowMs[0],
                        sampleCount = 5,
                    )
                )
                val syncReply = reader.awaitReply("C1000000-0000-4000-8000-000000000001")
                assertTrue(syncReply.accepted)
                assertEquals(24.5, syncReply.status!!.clockOffsetMs!!, 0.001)
                assertEquals(1.8, syncReply.status!!.clockUncertaintyMs!!, 0.001)

                // 2. Subsequent raw Ping without verified offset MUST NOT downgrade the verified lan_ntp estimate.
                send(StageCamCommand.Ping(timestampMs = nowMs[0] - 500L))
                reader.nextEvent() as StageCamEvent.Pong
                assertEquals(ClockSyncEstimate.SOURCE_LAN_NTP, sm.currentClockSyncEstimate()?.source)
                assertEquals(24.5, sm.currentClockSyncEstimate()!!.offsetMs, 0.001)

                // 3. Cue while stopped is rejected cleanly without starting recording.
                send(
                    StageCamCommand.AddCue(
                        requestID = "C2000000-0000-4000-8000-000000000002",
                        cue = TakeCuePayload(
                            id = "AAAAAAAA-BBBB-4CCC-8DDD-000000000001",
                            label = "Idle Cue",
                        ),
                    )
                )
                val idleCueReply = reader.awaitReply("C2000000-0000-4000-8000-000000000002")
                assertFalse(idleCueReply.accepted)
                assertEquals("not_recording", idleCueReply.errorCode)
                assertFalse(sm.currentStatus().isRecording)

                // 4. StartRecording carries Start clock sync + TakeIdentity into hooks.
                send(
                    StageCamCommand.StartRecording(
                        requestID = "C3000000-0000-4000-8000-000000000003",
                        clockOffsetMs = 25.0,
                        clockUncertaintyMs = 1.2,
                        clockSyncSource = "lan_ntp",
                        takeIdentity = TakeIdentityPayload(
                            showID = "22222222-3333-4444-8555-666666666666",
                            showTitle = "Concert Night",
                            takeNumber = 4,
                            scene = "Set 2",
                            cameraAlias = "CAM-C",
                            cameraRole = "Balcony",
                        ),
                    )
                )
                val startReply = reader.awaitReply("C3000000-0000-4000-8000-000000000003")
                assertTrue(startReply.accepted)
                assertNotNull(capturedStartClock.get())
                assertEquals("lan_ntp", capturedStartClock.get()!!.source)
                assertEquals(25.0, capturedStartClock.get()!!.offsetMs, 0.001)
                assertEquals(1.2, capturedStartClock.get()!!.uncertaintyMs, 0.001)
                assertEquals("Concert Night", capturedIdentity.get()?.showTitle)
                assertEquals("CAM-C", capturedIdentity.get()?.cameraAlias)

                // 5. Idempotent UUID cues while recording (retry deduplicates; hook exception never stops recording).
                val cueId = "AAAAAAAA-BBBB-4CCC-8DDD-111111111111"
                send(
                    StageCamCommand.AddCue(
                        requestID = "C4000000-0000-4000-8000-000000000004",
                        cue = TakeCuePayload(id = cueId, label = "Encore", cueType = "segment", elapsedSeconds = 12.0),
                    )
                )
                assertTrue(reader.awaitReply("C4000000-0000-4000-8000-000000000004").accepted)

                send(
                    StageCamCommand.AddCue(
                        requestID = "C5000000-0000-4000-8000-000000000005",
                        cue = TakeCuePayload(id = cueId.lowercase(), label = "Encore", cueType = "segment", elapsedSeconds = 12.0),
                    )
                )
                assertTrue(reader.awaitReply("C5000000-0000-4000-8000-000000000005").accepted)

                send(
                    StageCamCommand.AddCue(
                        requestID = "C6000000-0000-4000-8000-000000000006",
                        cue = TakeCuePayload(
                            id = "AAAAAAAA-BBBB-4CCC-8DDD-222222222222",
                            label = "ThrowOnPersist",
                            cueType = "highlight",
                            elapsedSeconds = 20.0,
                        ),
                    )
                )
                assertTrue(reader.awaitReply("C6000000-0000-4000-8000-000000000006").accepted)
                assertTrue(sm.currentStatus().isRecording)
                assertEquals(2, sm.activeCues().size)

                // 6. StopRecording carries Stop clock sync observation into hooks.
                nowMs[0] += 120_000L
                send(
                    StageCamCommand.StopRecording(
                        requestID = "C7000000-0000-4000-8000-000000000007",
                        clockOffsetMs = 26.2,
                        clockUncertaintyMs = 1.4,
                        clockSyncSource = "lan_ntp",
                    )
                )
                val stopReply = reader.awaitReply("C7000000-0000-4000-8000-000000000007")
                assertTrue(stopReply.accepted)
                assertFalse(stopReply.status!!.isRecording)
                assertNotNull(capturedStopClock.get())
                assertEquals("lan_ntp", capturedStopClock.get()!!.source)
                assertEquals(26.2, capturedStopClock.get()!!.offsetMs, 0.001)
                assertEquals(1.4, capturedStopClock.get()!!.uncertaintyMs, 0.001)
                assertEquals(nowMs[0], capturedStopClock.get()!!.observedAtUtcMs)
            }
        } finally {
            server.stop()
        }
    }
}
