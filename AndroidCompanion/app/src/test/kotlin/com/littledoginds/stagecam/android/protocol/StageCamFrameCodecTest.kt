package com.littledoginds.stagecam.android.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class StageCamFrameCodecTest {

    @Test
    fun incrementalDecoderHandlesOneByteChunksAndCoalescedFrames() {
        val startCmd = StageCamCommand.StartRecording(requestID = "11111111-2222-4333-8444-555555555555")
        val stopCmd = StageCamCommand.StopRecording(
            requestID = "66666666-7777-4888-8999-000000000000",
            expectedTakeID = "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE",
        )
        val preview = PreviewFrame(
            sequence = 7L,
            width = 640,
            height = 360,
            codec = StageCamProtocol.PreviewCodec.JPEG,
            data = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xD9.toByte()),
        )

        val f1 = StageCamFrameCodec.encodeCommand(startCmd)
        val f2 = StageCamFrameCodec.encodeCommand(stopCmd)
        val f3 = StageCamFrameCodec.encodePreview(preview)

        // Exact hex vector verified against docs/protocols/stagecam-camera-node.md and Swift tests.
        val expectedPreviewWire = byteArrayOf(
            0x53, 0x54, 0x43, 0x4D, // "STCM"
            0x01,                   // version 1
            0x02,                   // kind previewBinary
            0x00, 0x00, 0x00, 0x0D, // payload length = 13
            0x00, 0x00, 0x00, 0x07, // sequence = 7
            0x02, 0x80.toByte(),    // width = 640
            0x01, 0x68,             // height = 360
            0x01,                   // codec = JPEG
            0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xD9.toByte(),
        )
        assertArrayEquals(expectedPreviewWire, f3)

        val combined = f1 + f2 + f3
        val decoder = IncrementalFrameDecoder()
        val decoded = mutableListOf<WireFrame>()
        for (b in combined) {
            decoded += decoder.append(byteArrayOf(b))
        }

        assertEquals(3, decoded.size)
        val p1 = (decoded[0] as WireFrame.ControlJson).payload
        val p2 = (decoded[1] as WireFrame.ControlJson).payload
        val p3 = (decoded[2] as WireFrame.Preview).frame
        assertEquals(startCmd, StageCamFrameCodec.decodeCommand(p1))
        assertEquals(stopCmd, StageCamFrameCodec.decodeCommand(p2))
        assertEquals(preview, p3)

        // Confirm separate command discriminators (never a toggle).
        val json1 = p1.decodeToString()
        val json2 = p2.decodeToString()
        assertTrue(json1.contains("\"type\":\"startRecording\""))
        assertTrue(json2.contains("\"type\":\"stopRecording\""))
        assertFalse(json1.contains("toggle"))
        assertFalse(json2.contains("toggle"))
    }

    @Test
    fun decoderRejectsInvalidMagicVersionKindAndOversizedLength() {
        fun expectError(bytes: ByteArray, check: (FrameError) -> Unit) {
            val decoder = IncrementalFrameDecoder()
            try {
                decoder.append(bytes)
                fail("Expected FrameError")
            } catch (e: FrameError) {
                check(e)
            }
        }

        expectError(byteArrayOf(0, 0, 0, 0, 1, 1, 0, 0, 0, 2)) {
            assertTrue(it is FrameError.InvalidMagic)
        }
        expectError(StageCamProtocol.MAGIC_BYTES + byteArrayOf(0x99.toByte(), 1, 0, 0, 0, 2)) {
            assertTrue(it is FrameError.UnsupportedVersion)
        }
        expectError(StageCamProtocol.MAGIC_BYTES + byteArrayOf(1, 0x7F, 0, 0, 0, 2)) {
            assertTrue(it is FrameError.UnknownFrameKind)
        }
        // High bit set (unsigned > 2 GB) must be caught as PayloadTooLarge, never negative!
        expectError(StageCamProtocol.MAGIC_BYTES + byteArrayOf(1, 1, 0x80.toByte(), 0, 0, 1)) {
            assertTrue(it is FrameError.PayloadTooLarge)
        }
    }

    @Test
    fun constantTimeAuthMatchesEmptyAndTrimmedTokens() {
        assertTrue(ConstantTimeAuth.tokensMatch(null, null))
        assertTrue(ConstantTimeAuth.tokensMatch("   ", "anything"))
        assertTrue(ConstantTimeAuth.tokensMatch("stage-2026", "  stage-2026 "))
        assertFalse(ConstantTimeAuth.tokensMatch("stage-2026", "stage-2025"))
        assertFalse(ConstantTimeAuth.tokensMatch("stage-2026", null))
    }

    @Test
    fun statusSerializationEmitsAllRequiredSwiftKeys() {
        val status = PhoneCameraStatus(
            nodeID = "7F3C2E10-9B41-4A12-9C7A-1234567890AB",
            deviceName = "Galaxy S25 Ultra",
            modelName = "Samsung SM-S938U",
            osVersion = "Android 15 (API 35)",
            isRecording = false,
            activeLens = PhoneCameraLens.WIDE,
            availableLenses = listOf(
                PhoneLensDescriptor(PhoneCameraLens.ULTRA_WIDE, "0.6x", 0.6, "2", 13),
                PhoneLensDescriptor(PhoneCameraLens.WIDE, "1x", 1.0, "0", 24),
                PhoneLensDescriptor(PhoneCameraLens.TELEPHOTO, "3x", 3.0, "5", 67),
                PhoneLensDescriptor(PhoneCameraLens.SUPER_TELEPHOTO, "5x", 5.0, "6", 111),
            ),
            isPreviewStreaming = false,
        )
        val wire = StageCamFrameCodec.encodeEvent(StageCamEvent.Welcome(1, status))
        val json = wire.copyOfRange(StageCamProtocol.FRAME_HEADER_LENGTH, wire.size).decodeToString()

        assertTrue(json.contains("\"type\":\"welcome\""))
        assertTrue(json.contains("\"isRecording\":false"))
        assertTrue(json.contains("\"isPreviewStreaming\":false"))
        assertTrue(json.contains("\"platform\":\"android\""))
        assertTrue(json.contains("\"superTelephoto\""))
        assertTrue(json.contains("\"resolution\":\"4K\""))
        assertTrue(json.contains("\"containerFormat\":\"mp4-segmented\""))
    }
}
