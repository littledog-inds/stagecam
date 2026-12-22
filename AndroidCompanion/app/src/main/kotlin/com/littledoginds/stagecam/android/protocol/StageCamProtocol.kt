package com.littledoginds.stagecam.android.protocol

import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets

/**
 * Wire constants matching `StageCamKit/Sources/StageCamKit/PhoneCameraProtocol.swift` byte-for-byte.
 */
object StageCamProtocol {
    const val SERVICE_TYPE: String = "_stagecam._tcp"
    const val NSD_SERVICE_TYPE: String = "_stagecam._tcp."
    const val PROTOCOL_VERSION: Byte = 1
    const val DEFAULT_PORT: Int = 47812
    const val DEFAULT_FRAGMENT_INTERVAL_SECONDS: Double = 2.0
    const val FRAME_HEADER_LENGTH: Int = 10
    const val PREVIEW_HEADER_LENGTH: Int = 9
    const val MAX_FRAME_PAYLOAD_BYTES: Int = 2 * 1024 * 1024

    /** ASCII "STCM" frame sync header. */
    val MAGIC_BYTES: ByteArray = byteArrayOf(0x53, 0x54, 0x43, 0x4D)

    enum class FrameKind(val wireByte: Byte) {
        CONTROL_JSON(0x01),
        PREVIEW_BINARY(0x02);

        companion object {
            fun fromWireByte(raw: Byte): FrameKind? = entries.firstOrNull { it.wireByte == raw }
        }
    }

    enum class PreviewCodec(val wireByte: Byte) {
        JPEG(1),
        HEVC_ANNEX_B(2),
        AVC_ANNEX_B(3);

        companion object {
            fun fromWireByte(raw: Byte): PreviewCodec? = entries.firstOrNull { it.wireByte == raw }
        }
    }
}

data class PreviewFrame(
    val sequence: Long,
    val width: Int,
    val height: Int,
    val codec: StageCamProtocol.PreviewCodec = StageCamProtocol.PreviewCodec.JPEG,
    val data: ByteArray,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PreviewFrame) return false
        return sequence == other.sequence &&
            width == other.width &&
            height == other.height &&
            codec == other.codec &&
            data.contentEquals(other.data)
    }

    override fun hashCode(): Int {
        var result = sequence.hashCode()
        result = 31 * result + width
        result = 31 * result + height
        result = 31 * result + codec.hashCode()
        result = 31 * result + data.contentHashCode()
        return result
    }
}

sealed interface WireFrame {
    data class ControlJson(val payload: ByteArray) : WireFrame {
        override fun equals(other: Any?): Boolean =
            other is ControlJson && payload.contentEquals(other.payload)

        override fun hashCode(): Int = payload.contentHashCode()
    }

    data class Preview(val frame: PreviewFrame) : WireFrame
}

sealed class FrameError(message: String) : IllegalArgumentException(message) {
    class InvalidMagic : FrameError("Invalid StageCam LAN frame magic header.")
    class UnsupportedVersion(val version: Int) :
        FrameError("Unsupported StageCam LAN protocol version $version.")
    class UnknownFrameKind(val rawKind: Int) :
        FrameError("Unknown StageCam LAN frame kind 0x${rawKind.toString(16)}.")
    class PayloadTooLarge(val size: Long) :
        FrameError("StageCam LAN frame payload ($size bytes) exceeds safety limit.")
    class MalformedPreviewFrame : FrameError("Malformed binary preview frame.")
}

/**
 * Big-endian binary framing codec interoperable byte-for-byte with `PhoneCameraFrameCodec` in Swift.
 */
object StageCamFrameCodec {
    fun encodeCommand(command: StageCamCommand): ByteArray {
        val json = StageCamJson.encodeToString(StageCamCommand.serializer(), command)
        return encodeFrame(StageCamProtocol.FrameKind.CONTROL_JSON, json.toByteArray(StandardCharsets.UTF_8))
    }

    fun decodeCommand(jsonPayload: ByteArray): StageCamCommand {
        val text = String(jsonPayload, StandardCharsets.UTF_8)
        return StageCamJson.decodeFromString(StageCamCommand.serializer(), text)
    }

    fun encodeEvent(event: StageCamEvent): ByteArray {
        val json = StageCamJson.encodeToString(StageCamEvent.serializer(), event)
        return encodeFrame(StageCamProtocol.FrameKind.CONTROL_JSON, json.toByteArray(StandardCharsets.UTF_8))
    }

    fun decodeEvent(jsonPayload: ByteArray): StageCamEvent {
        val text = String(jsonPayload, StandardCharsets.UTF_8)
        return StageCamJson.decodeFromString(StageCamEvent.serializer(), text)
    }

    fun encodePreview(frame: PreviewFrame): ByteArray {
        if (frame.data.isEmpty()) throw FrameError.MalformedPreviewFrame()
        if (frame.width !in 0..0xFFFF || frame.height !in 0..0xFFFF) {
            throw FrameError.MalformedPreviewFrame()
        }
        val payload = ByteArray(StageCamProtocol.PREVIEW_HEADER_LENGTH + frame.data.size)
        val seq = frame.sequence and 0xFFFF_FFFFL
        payload[0] = ((seq ushr 24) and 0xFF).toByte()
        payload[1] = ((seq ushr 16) and 0xFF).toByte()
        payload[2] = ((seq ushr 8) and 0xFF).toByte()
        payload[3] = (seq and 0xFF).toByte()
        payload[4] = ((frame.width ushr 8) and 0xFF).toByte()
        payload[5] = (frame.width and 0xFF).toByte()
        payload[6] = ((frame.height ushr 8) and 0xFF).toByte()
        payload[7] = (frame.height and 0xFF).toByte()
        payload[8] = frame.codec.wireByte
        System.arraycopy(frame.data, 0, payload, StageCamProtocol.PREVIEW_HEADER_LENGTH, frame.data.size)
        return encodeFrame(StageCamProtocol.FrameKind.PREVIEW_BINARY, payload)
    }

    fun decodePreview(payload: ByteArray): PreviewFrame {
        if (payload.size <= StageCamProtocol.PREVIEW_HEADER_LENGTH) {
            throw FrameError.MalformedPreviewFrame()
        }
        val seq = ((payload[0].toLong() and 0xFF) shl 24) or
            ((payload[1].toLong() and 0xFF) shl 16) or
            ((payload[2].toLong() and 0xFF) shl 8) or
            (payload[3].toLong() and 0xFF)
        val width = ((payload[4].toInt() and 0xFF) shl 8) or (payload[5].toInt() and 0xFF)
        val height = ((payload[6].toInt() and 0xFF) shl 8) or (payload[7].toInt() and 0xFF)
        val codec = StageCamProtocol.PreviewCodec.fromWireByte(payload[8])
            ?: throw FrameError.MalformedPreviewFrame()
        val body = payload.copyOfRange(StageCamProtocol.PREVIEW_HEADER_LENGTH, payload.size)
        if (body.isEmpty()) throw FrameError.MalformedPreviewFrame()
        return PreviewFrame(sequence = seq, width = width, height = height, codec = codec, data = body)
    }

    fun encodeFrame(kind: StageCamProtocol.FrameKind, payload: ByteArray): ByteArray {
        if (payload.size > StageCamProtocol.MAX_FRAME_PAYLOAD_BYTES) {
            throw FrameError.PayloadTooLarge(payload.size.toLong())
        }
        val out = ByteArray(StageCamProtocol.FRAME_HEADER_LENGTH + payload.size)
        System.arraycopy(StageCamProtocol.MAGIC_BYTES, 0, out, 0, 4)
        out[4] = StageCamProtocol.PROTOCOL_VERSION
        out[5] = kind.wireByte
        val len = payload.size
        out[6] = ((len ushr 24) and 0xFF).toByte()
        out[7] = ((len ushr 16) and 0xFF).toByte()
        out[8] = ((len ushr 8) and 0xFF).toByte()
        out[9] = (len and 0xFF).toByte()
        System.arraycopy(payload, 0, out, StageCamProtocol.FRAME_HEADER_LENGTH, len)
        return out
    }
}

/**
 * Incremental TCP stream decoder handling arbitrary chunk boundaries and coalesced frames.
 * Mirrors `PhoneCameraFrameDecoder` in `PhoneCameraProtocol.swift`.
 */
class IncrementalFrameDecoder {
    private var buffer = ByteArray(0)

    fun reset() {
        buffer = ByteArray(0)
    }

    fun append(chunk: ByteArray, offset: Int = 0, length: Int = chunk.size - offset): List<WireFrame> {
        if (length <= 0) return emptyList()
        val combined = ByteArrayOutputStream(buffer.size + length)
        combined.write(buffer)
        combined.write(chunk, offset, length)
        var bytes = combined.toByteArray()
        var cursor = 0
        val frames = mutableListOf<WireFrame>()

        while (bytes.size - cursor >= StageCamProtocol.FRAME_HEADER_LENGTH) {
            val magicOk = bytes[cursor] == StageCamProtocol.MAGIC_BYTES[0] &&
                bytes[cursor + 1] == StageCamProtocol.MAGIC_BYTES[1] &&
                bytes[cursor + 2] == StageCamProtocol.MAGIC_BYTES[2] &&
                bytes[cursor + 3] == StageCamProtocol.MAGIC_BYTES[3]
            if (!magicOk) {
                reset()
                throw FrameError.InvalidMagic()
            }

            val version = bytes[cursor + 4]
            if (version != StageCamProtocol.PROTOCOL_VERSION) {
                reset()
                throw FrameError.UnsupportedVersion(version.toInt() and 0xFF)
            }

            val rawKind = bytes[cursor + 5]
            val kind = StageCamProtocol.FrameKind.fromWireByte(rawKind)
            if (kind == null) {
                reset()
                throw FrameError.UnknownFrameKind(rawKind.toInt() and 0xFF)
            }

            val payloadLengthLong = ((bytes[cursor + 6].toLong() and 0xFF) shl 24) or
                ((bytes[cursor + 7].toLong() and 0xFF) shl 16) or
                ((bytes[cursor + 8].toLong() and 0xFF) shl 8) or
                (bytes[cursor + 9].toLong() and 0xFF)
            if (payloadLengthLong > StageCamProtocol.MAX_FRAME_PAYLOAD_BYTES.toLong()) {
                reset()
                throw FrameError.PayloadTooLarge(payloadLengthLong)
            }

            val payloadLength = payloadLengthLong.toInt()
            val totalFrameLength = StageCamProtocol.FRAME_HEADER_LENGTH + payloadLength
            if (bytes.size - cursor < totalFrameLength) {
                break
            }

            val payloadStart = cursor + StageCamProtocol.FRAME_HEADER_LENGTH
            val payloadEnd = cursor + totalFrameLength
            val payload = bytes.copyOfRange(payloadStart, payloadEnd)
            cursor = payloadEnd

            when (kind) {
                StageCamProtocol.FrameKind.CONTROL_JSON -> {
                    frames += WireFrame.ControlJson(payload)
                }
                StageCamProtocol.FrameKind.PREVIEW_BINARY -> {
                    val preview = try {
                        StageCamFrameCodec.decodePreview(payload)
                    } catch (e: FrameError) {
                        reset()
                        throw e
                    }
                    frames += WireFrame.Preview(preview)
                }
            }
        }

        buffer = if (cursor < bytes.size) {
            bytes.copyOfRange(cursor, bytes.size)
        } else {
            ByteArray(0)
        }
        return frames
    }
}

/**
 * Constant-time token comparison matching `PhoneCameraAuth.tokensMatch` in Swift.
 */
object ConstantTimeAuth {
    fun tokensMatch(expected: String?, provided: String?): Boolean {
        val trimmedExpected = expected?.trim().orEmpty()
        if (trimmedExpected.isEmpty()) return true
        val trimmedProvided = provided?.trim().orEmpty()
        val a = trimmedExpected.toByteArray(StandardCharsets.UTF_8)
        val b = trimmedProvided.toByteArray(StandardCharsets.UTF_8)
        if (a.size != b.size) return false
        var diff = 0
        for (i in a.indices) {
            diff = diff or (a[i].toInt() xor b[i].toInt())
        }
        return diff == 0
    }
}
